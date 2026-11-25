## The add-on test bed: disposable guests from stock distribution images,
## driven through gosti.
##
## Every add-on gate runs in a guest the gate itself created, and destroys
## it afterwards. Two flavours:
##
## - **QEMU** (``gosti`` ``qemu-boot`` backend): a stock cloud image, booted
##   from a qcow2 overlay this run owns, seeded with a cloud-init NoCloud
##   volume that authorises a key this run generated, reached over SSH on a
##   loopback-forwarded port. amd64 guests run under KVM; arm64 and armhf
##   guests run under TCG. Every gate that boots, reboots or inspects the
##   disk image uses this flavour.
## - **Incus system containers** (``gosti`` ``incus`` backend): the inner
##   loop. systemd is the container's PID 1, but there is no kernel, boot
##   or disk image of its own, so an Incus run is never an acceptance run.
##
## *Ownership.* Nothing outside what a run created is touched:
##
## - each run claims a fresh directory ``<cache>/runs/<name>`` with an
##   exclusive ``mkdir`` and writes a random owner token into it; the disk,
##   seed and SSH key live there, and ``destroy`` removes the directory only
##   if the token still matches;
## - QEMU guests are processes named with this test bed's own prefix
##   (``repro-addon-tb-``), each with its own user-mode network (no host
##   bridge, nothing shared), and the disk is a qcow2 overlay over the
##   read-only cached base image;
## - Incus guests carry the run's token in ``user.gosti.owner`` and sit on
##   a bridge network created for the run with the same token; gosti refuses
##   to exec in, copy to, stop or delete either when the token differs.
##
## *Images* are pinned by digest (the distributions' own SHA-512 / SHA-256
## lists, dated directories, never ``latest``) and cached under
## ``$REPRO_ADDON_TESTBED_CACHE`` (default
## ``${XDG_CACHE_HOME:-~/.cache}/reprobuild/addon-testbed``). A cached file is
## re-verified before every use.
##
## *Base preparation.* After cloud-init finishes on the first boot, the test
## bed disables the distribution's periodic apt jobs (``apt-daily*``,
## ``unattended-upgrades``, and Debian 13's hourly ``apt-listchanges.timer``,
## whose service disables itself on its first run and so changes the
## unit-file and active-unit state of a run that straddles the hour; and
## Ubuntu's ``fwupd-refresh.timer``, hourly with a random delay, whose
## ``fwupd.service`` rewrites ``/etc/fwupd/fwupd.conf`` to mode 0640 on
## its first run, with ``motd-news.timer`` and ``ua-timer.timer`` for the
## same class of reason) and runs ``apt-get update`` once. The first keeps
## an unattended upgrade from changing ``dpkg-status`` in the middle of a
## gate -- the gates fingerprint the base and an upgrade is not the add-on's
## doing; A10 runs with them on. The second makes ``apt-get install`` work,
## which the falsifying mutation of the do-no-harm gate needs. Both happen
## before the baseline fingerprint, so they are part of the base, not of
## anything a gate measures.

import std/[json, net, options, os, osproc, posix, random, strutils, tables, times]

import nimcrypto/[hash, sha2]

import repro_addon/[fingerprint, ledger]

when defined(gostiAvailable):
  import gosti

type
  BaseImage* = object
    name*: string          ## e.g. "debian-13-amd64"
    debArch*: string       ## amd64 / arm64 / armhf
    url*: string
    algo*: string          ## sha512 / sha256
    digest*: string
    file*: string
    osId*: string
    versionId*: string
    note*: string
    displayAdapter*: bool
      ## The base does not boot without the QEMU machine's emulated display
      ## adapter, so every guest of it keeps one (``Guest.displayAdapter``).
      ## debian-13-amd64: with ``-vga none`` the guest resets right after
      ## GRUB's "Booting `Debian GNU/Linux'", before the kernel prints a
      ## line, and QEMU (``-no-reboot``) exits; with the adapter it reaches
      ## the login prompt (measured 2026-11-22 on nixos-ci-bare-002, QEMU
      ## 10.2.4, KVM and ``-cpu host`` or ``qemu64``; debian-12-amd64 and
      ## ubuntu-24.04-amd64 boot either way).

  TestBedError* = object of CatchableError

const
  BaseImages* = [
    BaseImage(name: "debian-13-amd64", debArch: "amd64",
      url: "https://cloud.debian.org/images/cloud/trixie/20261026-2643/debian-13-genericcloud-amd64-20261026-2643.qcow2",
      algo: "sha512",
      digest: "3ace18e33bdd036edb49d1f79342bd01d2ab980e35194edb0b410435cd543538d286a0bd13bbb0835f7862306e3d385ce2f6a70d8ecf0bd961111166adbc1b8e",
      file: "debian-13-genericcloud-amd64-20261026-2643.qcow2",
      osId: "debian", versionId: "13", displayAdapter: true),
    BaseImage(name: "debian-12-amd64", debArch: "amd64",
      url: "https://cloud.debian.org/images/cloud/bookworm/20261026-2643/debian-12-genericcloud-amd64-20261026-2643.qcow2",
      algo: "sha512",
      digest: "0464b5d4ae3aa4f658468d88da83af7857b71548b30d46dcb6282770955a747fb95a983476db90d25afd0653af607224c7ebd05122ab71faa106fd712aaad652",
      file: "debian-12-genericcloud-amd64-20261026-2643.qcow2",
      osId: "debian", versionId: "12"),
    BaseImage(name: "ubuntu-24.04-amd64", debArch: "amd64",
      url: "https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-amd64.img",
      algo: "sha256",
      digest: "04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94",
      file: "ubuntu-24.04-server-cloudimg-amd64-20261017.img",
      osId: "ubuntu", versionId: "24.04"),
    BaseImage(name: "debian-13-arm64", debArch: "arm64",
      url: "https://cloud.debian.org/images/cloud/trixie/20261026-2643/debian-13-genericcloud-arm64-20261026-2643.qcow2",
      algo: "sha512",
      digest: "71aa5d5dbcb3d9ecfe96bc3f6dd41b6805a0a41c852204a32747d230b64b95912297fb453b11a6031fd54d84a0a0a430e137d07e6986dc9ebc9d41483be003c4",
      file: "debian-13-genericcloud-arm64-20261026-2643.qcow2",
      osId: "debian", versionId: "13"),
    BaseImage(name: "ubuntu-24.04-armhf", debArch: "armhf",
      url: "https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-armhf.img",
      algo: "sha256",
      digest: "892d1f6228c85fb39638b07ccebf6c392fa5d9c84c956eeb7aa042c52a124483",
      file: "ubuntu-24.04-server-cloudimg-armhf-20261017.img",
      osId: "ubuntu", versionId: "24.04"),
    # Ubuntu 26.04 (A10: it joined the matrix with the 24.04 -> 26.04
    # release-upgrade gate; its coreutils is uutils' rust-coreutils).
    BaseImage(name: "ubuntu-26.04-amd64", debArch: "amd64",
      url: "https://cloud-images.ubuntu.com/releases/resolute/release-20261016/ubuntu-26.04-server-cloudimg-amd64.img",
      algo: "sha256",
      digest: "5645d0318ad21f643ebb1ac4567514620e9893380b07b0201fda163baa5b7eb5",
      file: "ubuntu-26.04-server-cloudimg-amd64-20261016.img",
      osId: "ubuntu", versionId: "26.04"),
    # Milestone A10's upgrade sources: images from BEFORE a point release,
    # so that upgrading them through the time-shifted snapshot mirror
    # (snapshot_mirror.nim) crosses one. Debian 13.7 was published on
    # 2026-09-12 and 12.15 on 2026-07-11 (the archives' Release files);
    # Ubuntu's base-files 13ubuntu10.4 (24.04.4) reached noble-updates
    # between 2026-01-01 and 2026-03-01 (snapshot.ubuntu.com). Each gate
    # checks the version it crossed rather than trusting these notes.
    BaseImage(name: "debian-13-20260831-amd64", debArch: "amd64",
      url: "https://cloud.debian.org/images/cloud/trixie/20260831-2587/debian-13-genericcloud-amd64-20260831-2587.qcow2",
      algo: "sha512",
      digest: "8ea9faae810043a0b35b0149f05014f26705c2339ffb11ead308f33e844a87cc3ef46ec81d5262b38817b6a88af404874d48a5857ebe072ef6a31dfb6e371f50",
      file: "debian-13-genericcloud-amd64-20260831-2587.qcow2",
      osId: "debian", versionId: "13", note: "13.6, before 13.7"),
    BaseImage(name: "debian-12-20260706-amd64", debArch: "amd64",
      url: "https://cloud.debian.org/images/cloud/bookworm/20260706-2531/debian-12-genericcloud-amd64-20260706-2531.qcow2",
      algo: "sha512",
      digest: "ee13b9618400b521b83d92dec5106c853c3290d14f25efbacb851828abceac1847b63d3d1bac8059d980c7d443efcbc7451fdd6648b2a134796b28563cedfda9",
      file: "debian-12-genericcloud-amd64-20260706-2531.qcow2",
      osId: "debian", versionId: "12", note: "before 12.15"),
    BaseImage(name: "ubuntu-24.04-20251213-amd64", debArch: "amd64",
      url: "http://cloud-images-archive.ubuntu.com/releases/noble/release-20251213/ubuntu-24.04-server-cloudimg-amd64.img",
      algo: "sha256",
      digest: "2b5f90ffe8180def601c021c874e55d8303e8bcbfc66fee2b94414f43ac5eb1f",
      file: "ubuntu-24.04-server-cloudimg-amd64-20251213.img",
      osId: "ubuntu", versionId: "24.04", note: "24.04.3, before 24.04.4"),
    BaseImage(name: "ubuntu-26.04-20260731-amd64", debArch: "amd64",
      url: "https://cloud-images.ubuntu.com/releases/resolute/release-20260731/ubuntu-26.04-server-cloudimg-amd64.img",
      algo: "sha256",
      digest: "9dc7c5363c0146a08ba0c9aa834d82c2c6dfbb1c471ad9a2f0aba1189e21be05",
      file: "ubuntu-26.04-server-cloudimg-amd64-20260731.img",
      osId: "ubuntu", versionId: "26.04",
      note: "base-files 14ubuntu6.1; 6.2 (26.04.1) reached resolute-updates in August 2026"),
  ]

  FixtureFloorWaiver* = "  floorExceptions = [\"serviceFloor: a test " &
    "fixture that runs the base's own binaries\"]\n"
    ## The canonical-text field that waives the add-on's hardening floor
    ## (spec §10.1) for a fixture unit: the gates of the other milestones
    ## run the base's own ``/bin/sleep``, ``/bin/sh`` or ``python3`` as
    ## root, which the floor's exec confinement rightly refuses, and their
    ## units must keep the bytes they were measured with. A waived unit is
    ## rendered exactly as written; the waiver is printed in every plan.
    ## An agent apply refuses a new unit under it (spec §10.1, *An agent
    ## apply never weakens the floor*; threat model C102): a gate that
    ## hands such a unit to the agent deploys it first through an
    ## operator's apply (``operatorDeploysWaived``).
  DefaultBases* = ["debian-12-amd64", "debian-13-amd64", "ubuntu-24.04-amd64"]
    ## The amd64 matrix run under KVM when ``REPRO_ADDON_BASES`` is unset.

  QemuNamePrefix* = "repro-addon-tb-"
  IncusNamePrefix* = "repro-addon-tb-"

  IncusImages* = {"debian-13-amd64": "images:debian/13",
                  "debian-12-amd64": "images:debian/12",
                  "ubuntu-24.04-amd64": "images:ubuntu/24.04"}.toTable

proc baseNamed*(name: string): BaseImage =
  for b in BaseImages:
    if b.name == name: return b
  raise newException(TestBedError, "unknown test-bed base: " & name)

proc selectedBases*(): seq[BaseImage] =
  let env = getEnv("REPRO_ADDON_BASES")
  if env.len == 0:
    for n in DefaultBases: result.add(baseNamed(n))
  else:
    for n in env.split(','):
      if n.strip().len > 0: result.add(baseNamed(n.strip()))

proc gatesEnabled*(): bool = getEnv("REPRO_ADDON_VM_GATES") == "1"

proc useIncus*(): bool = getEnv("REPRO_ADDON_BACKEND") == "incus"

proc reproRoot*(): string =
  ## The reprobuild checkout (tests run from it).
  result = getEnv("REPROBUILD_SOURCE_ROOT")
  if result.len == 0: result = getCurrentDir()

proc staticCc*(debArch: string): string =
  ## The static (musl) gcc for a guest of ``debArch``: the same nixpkgs
  ## attribute ``scripts/build_addon_static.sh`` builds the add-on with, so a
  ## fixture binary and the add-on target the same machine.
  let attr = case debArch
    of "amd64": "pkgsStatic"
    of "arm64": "pkgsCross.aarch64-multiplatform.pkgsStatic"
    of "armhf": "pkgsCross.armv7l-hf-multiplatform.pkgsStatic"
    else: raise newException(TestBedError, "no static toolchain for " & debArch)
  let (o, c) = execCmdEx("nix build --no-link --print-out-paths " &
    "--inputs-from " & quoteShell(reproRoot()) & " nixpkgs#" & attr &
    ".stdenv.cc")
  if c != 0:
    raise newException(TestBedError, "building the static toolchain for " &
      debArch & " failed: " & o)
  for p in o.splitLines():
    if p.strip().len == 0: continue
    for g in walkFiles(p.strip() / "bin" / "*-gcc"):
      return g
  raise newException(TestBedError, "no gcc in the static toolchain: " & o)

proc cacheDir*(): string =
  result = getEnv("REPRO_ADDON_TESTBED_CACHE")
  if result.len == 0:
    let xdg = getEnv("XDG_CACHE_HOME")
    result = (if xdg.len > 0: xdg else: getHomeDir() / ".cache") /
             "reprobuild" / "addon-testbed"
  createDir(result)

proc recordsDir*(): string =
  result = getEnv("REPRO_ADDON_RECORDS")
  if result.len == 0: result = reproRoot() / "build" / "addon-gates" / "records"
  createDir(result)

# ---------------------------------------------------------------------------
# The add-on artefact under test.
# ---------------------------------------------------------------------------

proc mutation*(): string = getEnv("REPRO_ADDON_MUTATION")

proc testSeams*(): bool =
  ## The gate runs the build with the switch's pause points
  ## (``repro_addon/seams``, ``scripts/build_addon_static.sh --test-seams``).
  getEnv("REPRO_ADDON_TEST_SEAMS") == "1"

proc artefactDir*(): string =
  let m = mutation()
  if testSeams() and m.len > 0: reproRoot() / "build" / "addon-seams-mutations" / m
  elif testSeams(): reproRoot() / "build" / "addon-seams"
  elif m.len > 0: reproRoot() / "build" / "addon-mutations" / m
  else: reproRoot() / "build" / "addon"

proc artefact*(debArch: string): tuple[path, sha256: string] =
  ## The static ``repro`` for ``debArch`` and the digest its build
  ## published. Refuses a binary whose bytes no longer match its digest
  ## file: the gates must run what was published, and nothing else.
  let dir = artefactDir()
  let path = dir / debArch / "repro"
  let sumFile = dir / debArch / "repro.sha256"
  if not fileExists(path) or not fileExists(sumFile):
    raise newException(TestBedError, "no add-on artefact at " & path &
      "; build it with scripts/build_addon_static.sh" &
      (if mutation().len > 0: " --mutation " & mutation() else: "") &
      (if testSeams(): " --test-seams" else: "") &
      " " & debArch)
  let published = readFile(sumFile).splitWhitespace()[0]
  var ctx: sha256
  ctx.init()
  let bytes = readFile(path)
  ctx.update(bytes)
  let actual = toLowerAscii($ctx.finish())
  if actual != published:
    raise newException(TestBedError, path & " hashes to " & actual &
      " but its published digest is " & published)
  (path, published)

# ---------------------------------------------------------------------------
# Images.
# ---------------------------------------------------------------------------

proc fileDigest*(path, algo: string): string =
  ## The ``algo`` (``sha512`` / ``sha256``) digest of a file, lowercase hex.
  var f = open(path, fmRead)
  defer: f.close()
  var buf = newString(1 shl 20)
  if algo == "sha512":
    var ctx: sha512
    ctx.init()
    while true:
      let n = f.readBuffer(addr buf[0], buf.len)
      if n <= 0: break
      ctx.update(cast[ptr byte](addr buf[0]), uint(n))
    toLowerAscii($ctx.finish())
  else:
    var ctx: sha256
    ctx.init()
    while true:
      let n = f.readBuffer(addr buf[0], buf.len)
      if n <= 0: break
      ctx.update(cast[ptr byte](addr buf[0]), uint(n))
    toLowerAscii($ctx.finish())

proc fetchImage*(b: BaseImage): string =
  ## The verified cached image, downloading it first if needed. A cached
  ## file with the wrong digest is an error, never silently replaced.
  let dir = cacheDir() / "images"
  createDir(dir)
  result = dir / b.file
  if not fileExists(result):
    let part = result & ".part-" & $getCurrentProcessId()
    let rc = execCmd("curl -sSfL --retry 3 -o " & quoteShell(part) & " " &
                     quoteShell(b.url))
    if rc != 0:
      removeFile(part)
      raise newException(TestBedError, "download failed: " & b.url)
    let d = fileDigest(part, b.algo)
    if d != b.digest:
      removeFile(part)
      raise newException(TestBedError, b.url & ": " & b.algo & " " & d &
        " does not match the pin " & b.digest)
    moveFile(part, result)
  let d = fileDigest(result, b.algo)
  if d != b.digest:
    raise newException(TestBedError, "cached image " & result &
      " does not match its pin (" & b.algo & " " & d & "); delete it by hand " &
      "after checking why")

# ---------------------------------------------------------------------------
# Runs and guests.
# ---------------------------------------------------------------------------

type
  GuestKind* = enum gkQemu, gkIncus

  Guest* = ref object
    base*: BaseImage
    kind*: GuestKind
    name*: string
    runDir*: string
    ownerToken*: string
    diskPath*: string
    cpus*: int
      ## Virtual CPUs; 0 means the test bed's default for the architecture.
    memoryMB*: int
      ## Guest memory; 0 means the test bed's default (2048).
    seedPath*: string
    keyPath*: string
    serialLog*: string
    booted*: bool
    log*: seq[string]
    notedTaints*: seq[string]
      ## The kernel taint values whose warnings ``accountKernelTaint`` logged.
    dataDisks*: seq[string]
      ## Extra writable disks attached after the boot disk (``/dev/vdb``,
      ## ...), each a ``DataDisk`` the gate owns: destroying the guest does
      ## not delete them (QEMU only).
    displayAdapter*: bool
      ## Keep the QEMU machine's emulated display adapter (q35's ``VGA``).
      ## False, the default: the guest boots without one (gosti's
      ## ``noDisplayDevice``, QEMU ``-vga none``). The guests are reached
      ## over SSH and the serial console and never draw; under a heavily
      ## loaded host the guest kernel's ``bochs-drm`` driver for the
      ## adapter times out waiting for vblank, raises a ``WARNING`` and sets
      ## ``kernel.tainted``, which a gate's fingerprint comparison reads as
      ## a change the add-on did not make (reprobuild-pm issue
      ## ``2026-11-18-arch-test-bed-guests-emulated-display-raises-kernel-warnings-under-load``).
      ## Set it only for a base whose own boot needs a display device, such
      ## as a desktop session on the guest.
    uefi*: bool
      ## Boot amd64 under UEFI (OVMF) rather than legacy BIOS: a guest whose
      ## disk has only an EFI boot loader (the Omarchy guest's Limine).
      ## ARM guests always boot UEFI.
    networkIsolated*: bool
      ## No network at all beyond the SSH forward (QEMU ``restrict=on``, no
      ## relay): what a guest that must resolve nothing from the network
      ## boots with.
    relayPort*: int
      ## > 0: the guest's network is restricted (QEMU ``restrict=on``) and
      ## its only reachable service is ``GuestProxyAddress:GuestProxyPort``,
      ## relayed by ``socat`` to this loopback port on the host (the
      ## time-shifted snapshot mirror).
    when defined(gostiAvailable):
      extraNics*: seq[ExtraNic]
        ## NICs after the user-mode one, each on a datagram link to one
        ## other guest of the gate (gosti ``BootMediaSpec.extraNics``):
        ## the network class's test LAN (``lanPair``). QEMU only.
      qemu*: QemuBootBackend
      incus*: IncusBackend
      vm*: VmHandle
      incusNetwork*: string

  DataDisk* = object
    ## A disk that outlives the guests it is attached to: created in a run
    ## directory of its own (claimed and token-owned like a guest's), so a
    ## gate can shut one guest down and attach the same disk to the next --
    ## the shape of a reinstall that keeps a data disk.
    path*: string
    dir*: string
    token*: string

  ExecOut* = object
    exitCode*: int
    stdout*: string
    stderr*: string

proc note*(g: Guest; s: string) =
  let line = $now() & " [" & g.name & "] " & s
  g.log.add(line)
  stderr.writeLine(line)

proc randomHex*(n: int): string =
  var r = initRand()
  for i in 0 ..< n:
    result.add(toHex(r.rand(15), 1).toLowerAscii())

proc claimRunDir*(name: string): tuple[dir, token: string] =
  ## Claim ``<cache>/runs/<name>`` with an exclusive ``mkdir`` and a fresh
  ## owner token (see the module header).
  let runs = cacheDir() / "runs"
  createDir(runs)
  let dir = runs / name
  # createDir would adopt an existing directory; an exclusive mkdir does not.
  if posix.mkdir(dir.cstring, Mode(0o700)) != 0:
    raise newException(TestBedError, "run directory already exists: " & dir)
  let token = randomHex(32)
  writeFile(dir / "owner-token", token)
  (dir, token)

proc releaseRunDir*(dir, token: string) =
  ## Remove a run directory, only while its owner token is still ``token``.
  if dir.len == 0 or not dirExists(dir): return
  let f = dir / "owner-token"
  if not fileExists(f) or readFile(f) != token:
    raise newException(TestBedError, "refusing to remove " & dir &
      ": its owner token is not this run's")
  removeDir(dir)

proc newDataDisk*(sizeGiB: int): DataDisk =
  ## An empty qcow2 disk of ``sizeGiB`` in a run directory of its own.
  let name = QemuNamePrefix & "data-" & $getCurrentProcessId() & "-" &
    randomHex(6)
  let (dir, token) = claimRunDir(name)
  result = DataDisk(path: dir / "data.qcow2", dir: dir, token: token)
  if execCmd("qemu-img create -q -f qcow2 " & quoteShell(result.path) & " " &
             $sizeGiB & "G") != 0:
    releaseRunDir(dir, token)
    raise newException(TestBedError, "qemu-img create of a data disk failed")

proc release*(d: DataDisk) =
  ## Delete the disk and its directory (only when the token is still ours).
  if d.dir.len > 0:
    releaseRunDir(d.dir, d.token)

proc freePort*(): int =
  ## A loopback TCP port the kernel just handed out (bound to port 0 and
  ## released again).
  let s = newSocket()
  defer: s.close()
  s.bindAddr(Port(0), "127.0.0.1")
  int(s.getLocalAddr()[1])

proc userData(pub: string): string =
  "#cloud-config\n" &
  "disable_root: false\n" &
  "ssh_pwauth: false\n" &
  "ssh_authorized_keys:\n" &
  "  - " & pub.strip() & "\n" &
  "growpart:\n  mode: auto\n  devices: ['/']\n"

when defined(gostiAvailable):
  const GostiHasNoDisplayDevice* = compiles(BootMediaSpec().noDisplayDevice)
    ## The gosti compiled against offers ``BootMediaSpec.noDisplayDevice``.
    ## The gates always do: ``scripts/run_addon_gate.sh`` refuses any gosti
    ## but ``gosti.pin``, which has it. A sibling checkout that predates it
    ## (CI's suite build clones gosti's ``dev``) still compiles, and its
    ## guests keep the adapter; the regression test then skips, saying so.

  proc qemuArch(b: BaseImage): GuestArch =
    case b.debArch
    of "amd64": gaX86_64
    of "arm64": gaArm64
    else: gaArmv7

const
  GuestProxyAddress* = "10.0.2.100"
  GuestProxyPort* = 3128

proc newGuest*(b: BaseImage; diskGiB = 8; relayPort = 0; cpus = 0;
               memoryMB = 0; image = ""): Guest =
  ## Claim a run and prepare (not boot) a guest of ``b``. ``diskGiB`` is the
  ## overlay's virtual size (a release upgrade needs more than 8);
  ## ``cpus`` and ``memoryMB`` override the default size (0: the default).
  ## ``relayPort > 0`` restricts the guest's network to one service: the
  ## host's loopback ``relayPort``, at ``GuestProxyAddress:GuestProxyPort``.
  ## ``image``, when given, is the qcow2 the overlay is created over instead
  ## of ``b``'s cached download: an image the test bed built from ``b``
  ## (the Arch guests of ``arch_testbed.nim``), which the caller verified.
  when not defined(gostiAvailable):
    raise newException(TestBedError,
      "gosti is not available: set GOSTI_SRC to gosti's src directory")
  else:
    let name = QemuNamePrefix & $getCurrentProcessId() & "-" & randomHex(6)
    let (dir, token) = claimRunDir(name)
    result = Guest(base: b, name: name, runDir: dir, ownerToken: token,
                   cpus: cpus, memoryMB: memoryMB,
                   kind: (if useIncus(): gkIncus else: gkQemu),
                   relayPort: relayPort)
    if result.kind == gkIncus:
      if b.name notin IncusImages:
        raise newException(TestBedError, "no Incus image for " & b.name)
      result.incus = newIncusBackend()
      return
    let image = if image.len > 0: image else: fetchImage(b)
    result.keyPath = dir / "id_ed25519"
    if execCmd("ssh-keygen -q -t ed25519 -N '' -C repro-addon-testbed -f " &
               quoteShell(result.keyPath)) != 0:
      raise newException(TestBedError, "ssh-keygen failed")
    result.seedPath = dir / "seed.iso"
    writeNoCloudIso(result.seedPath, userData(readFile(result.keyPath & ".pub")),
      "instance-id: " & name & "\nlocal-hostname: addon-tb\n")
    result.diskPath = dir / "disk.qcow2"
    let fmt = if b.file.endsWith(".img"): "qcow2" else: "qcow2"
    if execCmd("qemu-img create -q -f qcow2 -F " & fmt & " -b " &
               quoteShell(image) & " " & quoteShell(result.diskPath) &
               " " & $diskGiB & "G") != 0:
      raise newException(TestBedError, "qemu-img create failed")
    result.serialLog = dir / "serial.log"
    result.qemu = newQemuBootBackend(stateDir = cacheDir() / "qemu-state",
      namePrefix = QemuNamePrefix, sshUser = "root", sshKeyPath = result.keyPath)

proc newImageGuest*(b: BaseImage; image, keyPath: string; diskGiB = 0):
    Guest =
  ## Claim a run and prepare (not boot) a guest that boots a SYNTHESISED
  ## image (`repro infra image`, A16) rather than the cached base: the disk
  ## is a qcow2 overlay over ``image`` (raw, read-only to QEMU), and there is
  ## no seed volume -- the image carries its own cloud-init seed, which
  ## authorises ``keyPath``'s public half for root. ``b`` names the
  ## architecture and the base the image was built from.
  when not defined(gostiAvailable):
    raise newException(TestBedError,
      "gosti is not available: set GOSTI_SRC to gosti's src directory")
  else:
    if useIncus():
      raise newException(TestBedError, "an image guest boots a disk image; " &
        "it is QEMU only")
    let name = QemuNamePrefix & "img-" & $getCurrentProcessId() & "-" &
      randomHex(6)
    let (dir, token) = claimRunDir(name)
    result = Guest(base: b, name: name, runDir: dir, ownerToken: token,
                   kind: gkQemu, keyPath: keyPath)
    result.diskPath = dir / "disk.qcow2"
    var cmd = "qemu-img create -q -f qcow2 -F raw -b " & quoteShell(image) &
      " " & quoteShell(result.diskPath)
    if diskGiB > 0: cmd.add " " & $diskGiB & "G"
    if execCmd(cmd) != 0:
      raise newException(TestBedError, "qemu-img create over " & image &
        " failed")
    result.serialLog = dir / "serial.log"
    result.qemu = newQemuBootBackend(stateDir = cacheDir() / "qemu-state",
      namePrefix = QemuNamePrefix, sshUser = "root", sshKeyPath = keyPath)

proc bootTimeout(g: Guest): int =
  case g.base.debArch
  of "amd64": 300
  else: 2400            # TCG emulation

when defined(gostiAvailable):
  proc restrictNetwork(g: Guest; spec: var BootMediaSpec) =
    if g.networkIsolated and g.relayPort <= 0:
      spec.networkRestricted = true
      return
    if g.relayPort <= 0: return
    let socat = findExe("socat")
    if socat.len == 0:
      raise newException(TestBedError, "socat is not on PATH; a restricted " &
        "guest reaches the snapshot mirror through it")
    spec.networkRestricted = true
    spec.guestForwards = @[GuestForward(guestAddress: GuestProxyAddress,
      guestPort: GuestProxyPort,
      command: @[socat, "STDIO", "TCP:127.0.0.1:" & $g.relayPort])]

  proc qemuBootSpec*(g: Guest; readonly = false;
                     serialOnly = false): BootMediaSpec =
    ## The gosti boot spec of ``g`` (QEMU guests): what ``boot`` and, with
    ## ``serialOnly``, ``bootNoWait`` hand ``bootFromMedia``. The network
    ## restriction is added by the caller. A serial-only boot keeps the
    ## architecture's default size and attaches no data disk.
    result = BootMediaSpec(name: g.name, kind: bmkQcow2,
      mediaPath: g.diskPath, secondaryIsoPath: g.seedPath,
      cpus: (if g.cpus > 0 and not serialOnly: g.cpus
             elif g.base.debArch == "amd64": 2 else: 4),
      memoryMB: (if g.memoryMB > 0 and not serialOnly: g.memoryMB else: 2048),
      generation: (if g.base.debArch == "amd64" and not g.uefi: 1 else: 2),
      acceleration: baAuto, sshForwardPort: freePort(),
      serialLogPath: g.serialLog, guestArch: qemuArch(g.base),
      diskReadonly: readonly, diskInPlace: true)
    when GostiHasNoDisplayDevice:
      result.noDisplayDevice = not (g.displayAdapter or g.base.displayAdapter)
    if not serialOnly:
      result.dataDiskPaths = g.dataDisks
    result.extraNics = g.extraNics

  proc bootQemu(g: Guest; readonly: bool) =
    var spec = g.qemuBootSpec(readonly)
    g.restrictNetwork(spec)
    g.note("booting " & g.base.name & (if readonly: " (disk read-only)" else: "") &
           (if g.relayPort > 0: " (network restricted to the mirror)" else: ""))
    g.vm = g.qemu.bootFromMedia(spec)
    g.qemu.startAndAwaitReady(g.vm, timeoutSec = g.bootTimeout())
    g.booted = true
    g.note("ssh ready on port " & $g.vm.sshPort)

  proc bootIncus(g: Guest) =
    # Bridge names are kernel interface names: at most 15 characters, and
    # incus wants them to start and end alphanumeric.
    g.incusNetwork = "ratb" & g.ownerToken[0 ..< 10]
    let third = 100 + (getCurrentProcessId() mod 100)
    discard g.incus.createOwnedNetwork(g.incusNetwork,
      "10.231." & $third & ".1/24", g.ownerToken)
    g.vm = g.incus.provisionEphemeralClone(EphemeralIncusSpec(name: g.name,
      baseImage: IncusImages[g.base.name], ownerToken: g.ownerToken,
      network: g.incusNetwork))
    g.incus.startAndAwaitReady(g.vm, timeoutSec = 120)
    g.booted = true
    g.note("incus container running")

proc boot*(g: Guest; readonly = false) =
  when defined(gostiAvailable):
    if g.kind == gkIncus:
      if readonly:
        raise newException(TestBedError, "an Incus container has no disk " &
          "image to protect; read-only boots are QEMU only")
      bootIncus(g)
    else:
      bootQemu(g, readonly)


proc bootNoWait*(g: Guest) =
  ## Boot (read-write) without waiting for SSH: for a fixture that reports
  ## on the serial console instead of over the network.
  when defined(gostiAvailable):
    var spec = g.qemuBootSpec(serialOnly = true)
    g.restrictNetwork(spec)
    g.note("booting " & g.base.name & " (serial only)")
    g.vm = g.qemu.bootFromMedia(spec)
    g.booted = true

proc lanPair*(a, b: Guest; id = "lan0") =
  ## Wire ``a`` and ``b`` to each other with one more NIC each, named
  ## ``id`` in QEMU: a point-to-point Ethernet link of two unix datagram
  ## sockets, one in each guest's run directory (gosti ``ExtraNic``). Each
  ## guest's MAC is drawn once here and kept across its boots. Call before
  ## either boots.
  when defined(gostiAvailable):
    if a.kind != gkQemu or b.kind != gkQemu:
      raise newException(TestBedError, "a LAN between guests is QEMU only")
    proc mac(): string =
      result = "52:54:00"
      for i in 0 ..< 3: result.add(":" & randomHex(2))
    let sa = a.runDir / (id & ".sock")
    let sb = b.runDir / (id & ".sock")
    a.extraNics.add(ExtraNic(id: id, mac: mac(), localSocket: sa,
                             remoteSocket: sb))
    b.extraNics.add(ExtraNic(id: id, mac: mac(), localSocket: sb,
                             remoteSocket: sa))

proc lanMac*(g: Guest; id = "lan0"): string =
  ## The MAC of ``g``'s NIC ``id`` (``lanPair``); "" when it has none.
  when defined(gostiAvailable):
    for n in g.extraNics:
      if n.id == id: return n.mac

proc setLink*(g: Guest; id: string; up: bool) =
  ## Pull (``up = false``) or plug back the cable of ``g``'s NIC ``id``
  ## from outside the guest: QMP ``set_link`` (gosti ``setLink``), a
  ## channel that does not go through the guest's network.
  when defined(gostiAvailable):
    let r = g.qemu.setLink(g.vm, id, up)
    if not r.ok:
      raise newException(TestBedError, "set_link " & id & " " & $up &
        " failed: " & r.detail)
    g.note("set_link " & id & (if up: " up" else: " down"))

proc waitSerial*(g: Guest; needle: string; timeoutSec: int): string =
  ## Poll the serial log until it contains ``needle`` (or the guest's QEMU
  ## exits, or the timeout passes); return the log either way.
  let deadline = epochTime() + timeoutSec.float
  while epochTime() < deadline:
    if fileExists(g.serialLog):
      result = readFile(g.serialLog)
      if needle in result: return
    sleep(2000)
  if fileExists(g.serialLog): result = readFile(g.serialLog)

proc exec*(g: Guest; script: string; timeoutSec = 900): ExecOut =
  ## Run ``script`` with ``sh -c`` as root in the guest. A transport
  ## failure (ssh's exit 255 before the remote shell ran: a reset while
  ## the guest's sshd is still being restarted by cloud-init, a slow TCG
  ## guest) is retried a few times; a command that ran is never re-run.
  when defined(gostiAvailable):
    let backend: VmBackend = if g.kind == gkIncus: g.incus else: g.qemu
    for attempt in 1 .. 4:
      let r = backend.execInGuest(g.vm, initTable[string, string](),
                                  @["sh", "-c", script], timeoutSec = timeoutSec)
      let transport = g.kind == gkQemu and r.exitCode == 255 and
        ("kex_exchange_identification" in r.stderr or
         "Connection reset" in r.stderr or "Connection refused" in r.stderr or
         "Connection timed out" in r.stderr or "Connection closed" in r.stderr)
      if transport and attempt < 4:
        g.note("ssh transport failure, retrying: " & r.stderr.strip())
        sleep(5000)
        continue
      return ExecOut(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr)

proc run*(g: Guest; script: string; timeoutSec = 900): string =
  ## ``exec`` that must succeed; returns stdout.
  let r = g.exec(script, timeoutSec)
  if r.exitCode != 0:
    raise newException(TestBedError, "in " & g.name & ": `" & script &
      "` exited " & $r.exitCode & "\nstdout: " & r.stdout & "\nstderr: " &
      r.stderr)
  r.stdout

proc startGuestSession*(g: Guest; command, groupFile: string) =
  ## Start ``command`` (a ``sh`` command line) in the guest, detached from
  ## the exec channel in a session of its own, and record that session's
  ## process-group id in the guest file ``groupFile``. ``stopGuestSession``
  ## ends exactly that group: ``command`` and everything it starts.
  ##
  ## The recorded id is the ``$$`` of the ``sh`` that ``setsid`` made the
  ## session leader -- directly, or in the child it forks when its caller
  ## leads a group -- so it IS the group's id, and ``command`` runs in that
  ## group. A case therefore never has to find its helper again by name or
  ## command line (``pkill -f``), which is the habit
  ## ``scripts/check_pattern_kills.py`` refuses (reprobuild-pm issue
  ## 2026-11-13).
  discard g.run("rm -f " & quoteShell(groupFile) & "; setsid nohup sh -c " &
    quoteShell("echo $$ > " & quoteShell(groupFile) & "; " & command) &
    " > /dev/null 2>&1 < /dev/null &")
  discard g.run("for i in $(seq 100); do [ -s " & quoteShell(groupFile) &
    " ] && exit 0; sleep 0.1; done; echo 'no group id in " & groupFile &
    "' >&2; exit 1")

proc stopGuestSession*(g: Guest; groupFile: string; signal = "KILL";
                       waitSec = 30) =
  ## Send ``signal`` to the process group ``startGuestSession`` recorded in
  ## ``groupFile`` and wait, up to ``waitSec``, until the group has no
  ## member left. Signals only while the group still has members, so an id
  ## the guest has since reissued is never hit; a group already gone is not
  ## an error. ``signal`` is a name (``KILL``, ``TERM``): the guest's ``sh``
  ## may be dash, whose ``kill`` reads ``-<name> -<pgid>`` but not
  ## ``-s <name> -<pgid>``.
  discard g.exec("g=$(cat " & quoteShell(groupFile) & " 2>/dev/null); " &
    "case \"$g\" in ''|*[!0-9]*) exit 0 ;; esac; [ \"$g\" -gt 1 ] || exit 0; " &
    "kill -0 -$g 2>/dev/null || exit 0; kill -" & signal & " -$g; " &
    "i=0; while kill -0 -$g 2>/dev/null && [ $i -lt " & $(waitSec * 10) &
    " ]; do sleep 0.1; i=$((i + 1)); done", timeoutSec = waitSec + 60)

proc copyTo*(g: Guest; hostPath, guestPath: string) =
  when defined(gostiAvailable):
    if g.kind == gkIncus:
      g.incus.copyToGuest(g.vm, hostPath, guestPath)
    else:
      g.qemu.copyToGuest(g.vm, hostPath, guestPath)

proc copyFrom*(g: Guest; guestPath, hostPath: string) =
  ## Copy a guest file or directory (recursively) to the host (QEMU only).
  when defined(gostiAvailable):
    if g.kind == gkIncus:
      raise newException(TestBedError, "copyFrom is not supported on Incus")
    g.qemu.copyFromGuest(g.vm, guestPath, hostPath)

const
  PowerOffCommand* = "systemctl poweroff --check-inhibitors=no || " &
    "systemctl poweroff || poweroff"
    ## Power a guest off from a non-interactive session even while a logind
    ## inhibitor is held: without ``--check-inhibitors=no`` systemctl refuses
    ## ("Operation inhibited"), and a desktop base (the Omarchy guest's
    ## session) holds one (systemctl(1), ``--check-inhibitors``, systemd
    ## 248 and later; the plain forms are the fallback for an older one).
  RebootCommand* = "systemctl reboot --check-inhibitors=no || systemctl reboot"

proc shutdown*(g: Guest) =
  ## Power the guest off and wait for QEMU to exit (the disk is then
  ## quiescent and may be hashed). Incus containers are stopped.
  when defined(gostiAvailable):
    if not g.booted: return
    if g.kind == gkIncus:
      discard g.incus.runIncus(@["stop", g.name], timeoutSec = 120)
    else:
      discard g.exec(PowerOffCommand, timeoutSec = 30)
      if not g.qemu.waitForShutdown(g.vm, g.bootTimeout()):
        g.note("guest did not power off in time; stopping QEMU")
      g.qemu.stopAndCleanup(g.vm, deleteVm = true)
    g.booted = false

proc destroy*(g: Guest) =
  ## Tear everything this run created down. Safe from ``finally``.
  if g == nil: return
  when defined(gostiAvailable):
    try:
      if g.kind == gkIncus:
        if g.vm != nil: g.incus.stopAndCleanup(g.vm, deleteVm = true)
        if g.incusNetwork.len > 0:
          discard g.incus.deleteOwnedNetwork(g.incusNetwork, g.ownerToken)
      elif g.vm != nil:
        g.qemu.stopAndCleanup(g.vm, deleteVm = true)
    except CatchableError as e:
      g.note("teardown: " & e.msg)
  # The guest's serial console is the one record of what happened inside
  # it -- a reboot, the OOM killer, sshd or the network -- and the run
  # directory goes below. Kept beside the gate records under the guest's
  # name, so a failed cell can be explained after its teardown (A13 round
  # 6: an `scp` failure whose cause could not be found, its serial log
  # removed with the run).
  try:
    if g.serialLog.len > 0 and fileExists(g.serialLog):
      let kept = recordsDir() / "serial" / (g.name & ".serial.log")
      createDir(parentDir(kept))
      copyFile(g.serialLog, kept)
      g.note("serial console kept at " & kept)
  except CatchableError as e:
    g.note("teardown: keeping the serial console: " & e.msg)
  try:
    releaseRunDir(g.runDir, g.ownerToken)
  except CatchableError as e:
    g.note("teardown: " & e.msg)

proc diskSha256*(g: Guest): string =
  ## SHA-256 of the guest's own qcow2 overlay (the base image under it is
  ## read-only to QEMU).
  fileDigest(g.diskPath, "sha256")

proc prepareBase*(g: Guest) =
  ## First-boot completion and the test bed's two base adjustments (see the
  ## module header): no unattended apt runs, and fresh apt lists.
  discard g.exec("cloud-init status --wait >/dev/null 2>&1 || true",
                 timeoutSec = g.bootTimeout())
  discard g.run("systemctl disable --now apt-daily.timer " &
    "apt-daily-upgrade.timer apt-listchanges.timer fwupd-refresh.timer " &
    "motd-news.timer ua-timer.timer 2>/dev/null; " &
    "systemctl stop apt-daily.service apt-daily-upgrade.service " &
    "unattended-upgrades.service 2>/dev/null; " &
    "systemctl mask --now unattended-upgrades.service 2>/dev/null; true")
  discard g.run("apt-get update -qq", timeoutSec = 1800)
  # Let anything first boot started settle.
  discard g.exec("systemctl is-system-running --wait >/dev/null 2>&1; true",
                 timeoutSec = 600)

proc installArtefact*(g: Guest; dir = "/root/addon"): tuple[repro, sha: string] =
  ## Copy the static repro into the guest and verify it there against its
  ## published digest before it is ever executed -- the guest-side half of
  ## "the operator pins the digest on the command line".
  let a = artefact(g.base.debArch)
  discard g.run("mkdir -p " & dir)
  g.copyTo(a.path, dir & "/repro")
  discard g.run("cd " & dir & " && echo '" & a.sha256 & "  repro' | " &
                "sha256sum -c - && chmod 0755 repro && " &
                "ln -sf repro repro-addon-fingerprint")
  # The sandbox launcher a `linux.addOnTool` wrapper execs, beside the
  # binary as the add-on artefact ships it (build_addon_static.sh): the
  # tool's driver refuses to write a wrapper without it.
  let launcher = parentDir(a.path) / "reprobuild-sandbox-launcher"
  if not fileExists(launcher):
    raise newException(TestBedError, "no sandbox launcher beside " & a.path &
      "; rebuild it with scripts/build_addon_static.sh")
  g.copyTo(launcher, dir & "/reprobuild-sandbox-launcher")
  discard g.run("chmod 0755 " & dir & "/reprobuild-sandbox-launcher")
  (dir & "/repro", a.sha256)

proc ownedSnapshotNumbers*(listing: string):
    tuple[owned: seq[string]; problems: seq[string]] =
  ## From ``repro system addon root-snapshots``: the numbers of the add-on's
  ## snapshots a retained generation or a present marker owns, and every
  ## ``missing:`` line (a snapshot an owner records that is not on the
  ## host). An orphan or an unrecorded snapshot is in neither: it stays in
  ## the fingerprint, where a comparison sees it.
  for l in listing.splitLines():
    let line = l.strip()
    if line.len == 0: continue
    if line.startsWith("missing: "):
      result.problems.add(line)
      continue
    let hash = line.find('#')
    let sp = line.find(' ')
    let at = line.find(" owner=")
    if hash < 0 or sp < hash or at < 0:
      result.problems.add("unreadable root-snapshots line: " & line)
      continue
    let owner = line[at + " owner=".len .. ^1]
    if owner.startsWith("generation ") or owner.startsWith("marker "):
      result.owned.add(line[hash + 1 ..< sp])

proc withoutOwnedSnapshots*(fingerprint: string; owned: openArray[string]): string =
  ## ``fingerprint`` without the ``btrfs-subvolumes`` records of the
  ## snapshots in ``owned`` (``<subvolume>/.snapshots/<n>/snapshot``).
  for line in fingerprint.splitLines(keepEol = true):
    if line.startsWith("btrfs-subvolumes\t"):
      let key = line.split('\t')[1]
      var drop = false
      for n in owned:
        let tail = ".snapshots/" & n & "/snapshot"
        if key == tail or key.endsWith("/" & tail): drop = true
      if drop: continue
    result.add(line)

proc accountedFingerprint*(g: Guest; repro, fingerprint: string): string =
  ## A fingerprint compared with another across the add-on's switches, on a
  ## base where the switch takes its own root snapshot (spec §7.2): each
  ## attempt's snapshot is a new subvolume, so two runs that reach the same
  ## generation never carry the same one, and identity cannot hold for
  ## them. Instead every snapshot the add-on owns -- a retained generation's
  ## or the present marker's, as ``repro system addon root-snapshots`` reads
  ## the state -- is checked to be on the host and then left out; any other
  ## add-on snapshot (an orphan a revert or sweep should have deleted, one
  ## uninstall left) stays in, for the comparison to see. On a base with no
  ## btrfs root nothing changes.
  ##
  ## Whether snapper's D-Bus service is up is left out too: the switch's
  ## snapshot starts it (as any ``snapper`` call does) and its own idle
  ## timeout stops it, so its ``active-units`` record says when the last
  ## snapshot was taken, not what the add-on changed.
  var fingerprint = fingerprint
  if "\nactive-units\tsnapperd.service\t" in fingerprint:
    var kept: string
    for line in fingerprint.splitLines(keepEol = true):
      if not line.startsWith("active-units\tsnapperd.service\t"): kept.add(line)
    fingerprint = kept
  if "\nbtrfs-subvolumes\t" notin fingerprint: return fingerprint
  let l = g.exec(repro & " system addon root-snapshots")
  if l.exitCode != 0:
    raise newException(TestBedError, "repro system addon root-snapshots " &
      "failed: " & l.stdout & l.stderr)
  let a = ownedSnapshotNumbers(l.stdout)
  if a.problems.len > 0:
    raise newException(TestBedError, "the add-on's root snapshots do not " &
      "account: " & a.problems.join("; "))
  withoutOwnedSnapshots(fingerprint, a.owned)

const
  TaintWarn* = "512"
    ## ``kernel.tainted`` with only TAINT_WARN (bit 9) set: the kernel hit a
    ## ``WARN()``; see
    ## https://docs.kernel.org/admin-guide/tainted-kernels.html
  KernelReportPattern* = "WARNING:|BUG:|Oops|general protection fault|" &
    "Kernel panic|watchdog: BUG|rcu_sched self-detected"
    ## The kernel log lines that report a kernel problem of any kind.
  DisplayVblankWarnSite* = "drm_atomic_helper_wait_for_vblanks"
    ## The function whose ``WARN`` a timed-out vblank wait raises.

proc isDisplayVblankOnlyTaint*(taint, kernelReports: string): bool =
  ## Whether a taint is nothing but the emulated display's vblank timeout:
  ## ``taint`` is exactly TAINT_WARN, ``kernelReports`` (the boot's kernel
  ## log lines matching ``KernelReportPattern``, ``journalctl -k -b``)
  ## holds at least one ``WARNING:`` and
  ## every line in it is a ``WARNING:`` raised in
  ## ``DisplayVblankWarnSite``. No report at all (a log that lost it) is
  ## false: the taint then stays unexplained.
  ##
  ## The Omarchy guest keeps its emulated display (its desktop session is
  ## part of the base, unlike the plain Arch guests', ``Guest.noDisplay``),
  ## and its ``bochs-drm`` raises ``[CRTC:..] vblank wait timed out`` when
  ## the build host is loaded: measured 2026-11-24 (AR6, reprobuild
  ## ``daa0b43196``) after one of ``hard_reset_at_every_step``'s resets on
  ## ``omarchy-amd64``. The display is not the add-on's, and a hard reset
  ## does not clear a taint the next boot happens to raise.
  if taint.strip() != TaintWarn: return false
  var warnings = 0
  for line in kernelReports.splitLines():
    let l = line.strip()
    if l.len == 0: continue
    if not (l.startsWith("WARNING:") and DisplayVblankWarnSite in l):
      return false
    inc warnings
  warnings > 0

proc accountKernelTaint*(g: Guest; fingerprint: string): string =
  ## ``fingerprint`` with a tainted kernel (``kernel.tainted`` not 0)
  ## accounted for. The kernel's log goes into the guest's log, once per
  ## taint value: the console runs quiet, so this is the only record of
  ## what warned (measured 2026-11-17: TAINT_WARN on arch-ext4-amd64, its
  ## cause lost with the guest). A taint that is only the emulated
  ## display's vblank timeout (``isDisplayVblankOnlyTaint``) is recorded as
  ## 0, with a note saying so; any other taint stays in the fingerprint, so
  ## a comparison sees it.
  var lines = fingerprint.splitLines()
  for idx, line in lines:
    if not line.startsWith("sysctl\tkernel.tainted\t"): continue
    let v = line.split('\t')[^1]
    if v == "0": continue
    if v notin g.notedTaints:
      g.notedTaints.add(v)
      g.note("kernel.tainted = " & v & "; the kernel's warnings:\n" &
        g.exec("dmesg --notime 2>/dev/null | grep -A40 -E 'cut here|WARNING:|Tainted:' | head -200").stdout)
    # Every kernel report this boot left, from both records: the journal
    # keeps what the ring buffer rotated out, ``dmesg`` what journald has
    # not stored. A journal that says it missed kernel messages leaves the
    # taint unexplained (the missed one may be the cause).
    let pat = quoteShell(KernelReportPattern)
    let reports = g.exec("{ journalctl -k -b --no-pager -o cat 2>/dev/null; " &
      "dmesg --notime 2>/dev/null; } | grep -E " & pat & "; true").stdout
    let missed = g.exec("journalctl -b --no-pager -o cat 2>/dev/null | " &
      "grep -qE 'Missed [0-9]+ kernel messages'").exitCode == 0
    if not missed and isDisplayVblankOnlyTaint(v, reports):
      g.note("kernel.tainted = " & v & " accounted as 0: every kernel " &
        "report is the emulated display's vblank timeout (" &
        DisplayVblankWarnSite & ")")
      lines[idx] = line[0 ..< line.len - v.len] & "0"
  lines.join("\n")

proc takeFingerprint*(g: Guest; repro: string): string =
  let fp = g.accountKernelTaint(g.run(repro & " system addon fingerprint"))
  g.accountedFingerprint(repro, fp)

proc gostiHead*(): string

proc writeRecord*(gate: string; data: JsonNode): string =
  ## Persist one gate run's record (what ran, against what, the verdict).
  if not data.hasKey("gosti"): data["gosti"] = %gostiHead()
  let path = recordsDir() / (gate & "-" & now().format("yyyyMMdd'T'HHmmss") &
                             "-" & $getCurrentProcessId() & ".json")
  writeFile(path, pretty(data) & "\n")
  path

proc gostiHead*(): string =
  ## The gosti revision this gate compiled against (``GOSTI_SRC``'s
  ## checkout), recorded with every gate run.
  let src = getEnv("GOSTI_SRC")
  if src.len == 0: return "unknown"
  let (o, c) = execCmdEx("git -C " & quoteShell(src / "..") & " rev-parse HEAD")
  result = if c == 0: o.strip() else: "unknown"
  let (s, _) = execCmdEx("git -C " & quoteShell(src / "..") &
                         " status --porcelain --untracked-files=no")
  if s.strip().len > 0: result.add("-dirty")

proc gitHead*(): string =
  let (o, c) = execCmdEx("git -C " & quoteShell(reproRoot()) &
                         " rev-parse HEAD")
  result = if c == 0: o.strip() else: "unknown"
  let (s, _) = execCmdEx("git -C " & quoteShell(reproRoot()) &
                         " status --porcelain --untracked-files=no")
  if s.strip().len > 0: result.add("-dirty")

# ---------------------------------------------------------------------------
# Comparisons the gates share. They run on the host, with the same library
# code the add-on uses, over text pulled out of the guest.
# ---------------------------------------------------------------------------



proc ledgerOf*(g: Guest): string =
  g.run("cat /var/lib/repro/system/addon-ledger")

proc planDigestOf*(preflightOutput: string): string =
  for line in preflightOutput.splitLines():
    if line.startsWith("plan digest:"):
      return line["plan digest:".len .. ^1].strip()
  raise newException(TestBedError, "no plan digest in preflight output:\n" &
                     preflightOutput)

const DbusActivatedSelfExiting* = ["NetworkManager-dispatcher.service",
                                   "snapperd.service"]
  ## Base units D-Bus starts on demand that exit by themselves once idle
  ## (``withoutBaseNoise``).

proc withoutBaseNoise*(d: seq[DiffEntry]): seq[DiffEntry] =
  ## The fingerprint differences the base makes on its own, removed by name
  ## and as narrowly as they happen. One so far: fwupd is D-Bus activated
  ## at an unpredictable moment, and its first start re-creates
  ## /etc/fwupd/fwupd.conf with mode 0640 (Ubuntu 24.04, measured
  ## 2026-10-30 inside a collision-matrix run). Only a change of that
  ## file's MODE is dropped; its content, owner or existence still count.
  for e in d:
    # The Arch guests' ESP is an automount (`/efi`, x-systemd.automount
    # with a 120 s idle timeout): whatever touched it last, its vfat mount
    # (`efi.mount`, the mounts record `/efi#2` under the autofs one) comes
    # and goes on its own between two fingerprints (measured 2026-11-17 on
    # arch-btrfs-amd64 in e2e_addon_switch_is_planned_exactly). Only that
    # mount's appearing or going is dropped; its options while it stays
    # still count.
    if (e.component == fcActiveUnits and e.key == "efi.mount" and
        (e.before.len == 0 or e.after.len == 0)) or
       (e.component == fcMounts and e.key.startsWith("/efi#") and
        (e.before.len == 0 or e.after.len == 0)):
      continue
    # A base unit D-Bus starts on demand and that exits by itself once
    # idle is up in one fingerprint and gone in the next whatever the
    # add-on does: NetworkManager's dispatcher (the Omarchy VM, measured
    # 2026-11-15 and 2026-11-19 in the determinism guard of
    # e2e_omarchy_addon_base_layer_refusal) and snapper's daemon. The
    # owner ruled them base variance in every gate's comparisons (spec
    # ReproOS-Add-On-Mode §13 decision 134, amended 2026-11-18). Only the
    # unit's appearing or going is dropped; a change of its state while it
    # stays still counts.
    if e.component == fcActiveUnits and e.key in DbusActivatedSelfExiting and
        (e.before.len == 0 or e.after.len == 0):
      continue
    if e.component == fcEtc and e.key == "/etc/fwupd/fwupd.conf" and
        e.before.len > 0 and e.after.len > 0:
      var b = e.before.splitWhitespace()
      var a = e.after.splitWhitespace()
      if a.len == b.len and a.len >= 2:
        a[1] = ""
        b[1] = ""
        if a == b: continue
    result.add(e)

proc deltaReport*(before, after: string; ledgerBefore, ledgerAfter: string):
    tuple[ok: bool; text: string] =
  ## Does ``fingerprint(after) - fingerprint(before)`` equal the delta the
  ## two ledgers account for, exactly? "" for a ledger means "no add-on".
  let lb = if ledgerBefore.len == 0: Ledger() else: parseLedger(ledgerBefore)
  let la = if ledgerAfter.len == 0: Ledger() else: parseLedger(ledgerAfter)
  let d = withoutBaseNoise(diff(parseFingerprint(before), parseFingerprint(after)))
  let r = matchExpectations(d, expectedDelta(lb, la))
  (r.ok, (if r.ok: "fingerprint diff == ledger delta (" & $d.len & " records)"
          else: renderExpectationReport(r)))

proc identityReport*(before, after: string;
                     exceptions: openArray[string] = []):
    tuple[ok: bool; text: string] =
  ## Byte identity modulo the enumerated exceptions.
  var rules: seq[ExceptionRule]
  for e in exceptions: rules.add(parseExceptionRule(e))
  let d = applyExceptions(withoutBaseNoise(diff(parseFingerprint(before),
                               parseFingerprint(after))), rules)
  (d.len == 0, (if d.len == 0: "fingerprints identical" else: renderDiff(d)))

proc waitPoweredOff*(g: Guest; timeoutSec: int): bool =
  ## Wait for a guest that is powering itself off (or rebooting: QEMU runs
  ## with ``-no-reboot``, so a reboot ends the process too), then release
  ## QEMU's run state. The disk, which this run owns, is kept.
  when defined(gostiAvailable):
    if not g.booted: return true
    result = g.qemu.waitForShutdown(g.vm, timeoutSec)
    g.qemu.stopAndCleanup(g.vm, deleteVm = true)
    g.booted = false

# ---------------------------------------------------------------------------
# Trust anchors for bootstrap.
# ---------------------------------------------------------------------------

import repro_peer_cache/auth as peerAuth

const TestCacheUrl* = "https://cache.addon-testbed.invalid:7878"
  ## Never contacted: nothing in the gates substitutes. It only has to be a
  ## syntactically valid cache URL for the trust configuration.

type Anchors* = object
  deploySigners*: seq[string]
  deploySignerKeys*: seq[peerAuth.PeerKeypair]
    ## The signers' key pairs, for a gate that publishes manifests.
  cachePublishers*: seq[string]
  flags*: string            ## the preflight / bootstrap options naming them

proc hexKey(k: openArray[byte]): string =
  for b in k: result.add(toHex(int(b), 2).toLowerAscii())

proc installAnchors*(g: Guest; dir = "/root/addon"): Anchors =
  ## Two deploy-signer keys and one cache-publisher key, freshly generated,
  ## written to anchor files and copied into the guest.
  for i in 0 ..< 2:
    let kp = peerAuth.generateKeypair()
    result.deploySignerKeys.add(kp)
    result.deploySigners.add(hexKey(kp.publicKey))
  result.cachePublishers.add(hexKey(peerAuth.generateKeypair().publicKey))
  writeFile(g.runDir / "deploy-signers.anchors",
            "# test deploy signers\n" & result.deploySigners.join("\n") & "\n")
  writeFile(g.runDir / "cache-publishers.anchors",
            result.cachePublishers.join("\n") & "\n")
  discard g.run("mkdir -p " & dir)
  g.copyTo(g.runDir / "deploy-signers.anchors", dir & "/deploy-signers.anchors")
  g.copyTo(g.runDir / "cache-publishers.anchors", dir & "/cache-publishers.anchors")
  result.flags = " --deploy-signers " & dir & "/deploy-signers.anchors" &
                 " --cache-publishers " & dir & "/cache-publishers.anchors" &
                 " --cache-url " & TestCacheUrl

# ---------------------------------------------------------------------------
# Steps the A3 gates share: bootstrapping a guest, applying a profile, and
# building an `equivs` fixture package inside the guest.
# ---------------------------------------------------------------------------

type
  StepFn* = proc(name: string; ok: bool; detail: string)
    ## A gate's step recorder (see each gate's ``runBase``).

type BaseAdapter* = object
  ## What a base needs of every profile and every bootstrap that the Debian
  ## bases do not: registered by ``gate_bases`` for the Omarchy VM, where
  ## every operator profile must name ``omarchyAccount`` and the preflight
  ## and bootstrap must be given the host's first profile (spec §4.3.2,
  ## §6.1, §8.5). Nil procs: nothing changes (every Debian base).
  profileText*: proc (g: Guest; text: string): string
    ## ``text`` as this guest's profiles must read
  bootstrapFlags*: proc (g: Guest): string
    ## extra preflight and bootstrap flags

var baseAdapter*: BaseAdapter

proc bootstrapAddonWithAnchors*(g: Guest; repro: string; step: StepFn):
    tuple[ok: bool; anchors: Anchors] =
  ## Preflight, then bootstrap with the acknowledged plan digest; also
  ## returns the anchors (with the deploy signers' key pairs), for a gate
  ## that publishes signed manifests. ``ok`` is false when either failed
  ## (the step is recorded red).
  let anchors = g.installAnchors()
  result.anchors = anchors
  let extra = if baseAdapter.bootstrapFlags != nil: baseAdapter.bootstrapFlags(g)
              else: ""
  let pre = g.exec(repro & " system addon preflight" & anchors.flags & extra)
  step("preflight is compatible", pre.exitCode == 0, pre.stdout & pre.stderr)
  if pre.exitCode != 0: return
  let boot = g.exec(repro & " system addon bootstrap --plan " &
                    planDigestOf(pre.stdout) & anchors.flags & extra,
                    timeoutSec = 1800)
  step("bootstrap", boot.exitCode == 0, boot.stdout & boot.stderr)
  result.ok = boot.exitCode == 0

proc bootstrapAddon*(g: Guest; repro: string; step: StepFn): bool =
  ## Preflight, then bootstrap with the acknowledged plan digest. False when
  ## either failed (the step is recorded red).
  g.bootstrapAddonWithAnchors(repro, step).ok

proc putProfile*(g: Guest; name, text: string): string =
  ## Write a profile into the guest; returns its guest path. The base's
  ## adapter (``baseAdapter.profileText``) sees it first.
  let text = if baseAdapter.profileText != nil: baseAdapter.profileText(g, text)
             else: text
  writeFile(g.runDir / (name & ".profile"), text)
  result = "/root/addon/" & name & ".profile"
  g.copyTo(g.runDir / (name & ".profile"), result)

proc applyProfile*(g: Guest; repro, name, text: string; flags = ""): ExecOut =
  ## ``repro infra apply --profile <text>`` in the guest. In the seam build
  ## a foreground apply never means to pause, so any pause control left in
  ## the state directory is stale and is removed first: a reset can bring
  ## back one a paused switch had consumed (its unlink is not synced, see
  ## ``waitReasserted``), and on a btrfs root one came back where clearing
  ## after the reset did not catch it (measured 2026-11-17 on
  ## arch-btrfs-amd64: the next foreground apply waited at ``step-3`` for a
  ## resume nobody sent).
  if testSeams():
    discard g.run("rm -f /var/lib/repro/system/addon/test-pause-at " &
      "/var/lib/repro/system/addon/test-paused-at " &
      "/var/lib/repro/system/addon/test-resume; sync")
  let p = g.putProfile(name, text)
  g.exec(repro & " infra apply --profile " & p & flags, timeoutSec = 1200)

proc operatorDeploysWaived*(g: Guest; repro, name, text: string;
                           step: StepFn): bool =
  ## The first deployment of fixture units under ``FixtureFloorWaiver``,
  ## as an operator's apply of the profile ``text``: the accepted trade-off
  ## of spec §10.1, *An agent apply never weakens the floor* (threat model
  ## C102). An agent apply refuses a new unit with the whole-floor waiver,
  ## and applies later generations of a stored one whose waiver and
  ## account stay as they were.
  ## So ``text`` names each waived unit the agent will apply, under the
  ## same waiver and account settings as the agent's generation. False
  ## (the step recorded red) when the apply failed. On a host with the
  ## deploy agent's units, the switch re-arms the fetch timer: the caller
  ## takes a new tick baseline (``recordTimerBaseline``) after it.
  let r = g.applyProfile(repro, name, text)
  step("an operator's apply deploys the waived fixture units first",
       r.exitCode == 0, r.stdout & r.stderr)
  r.exitCode == 0

proc planProfile*(g: Guest; repro, name, text: string; flags = ""): ExecOut =
  ## ``repro infra plan --profile <text>`` in the guest.
  let p = g.putProfile(name, text)
  g.exec(repro & " infra plan --profile " & p & flags)

proc adoptResource*(g: Guest; repro, name, text, address: string): ExecOut =
  ## ``repro system adopt <address> --profile <text>`` in the guest.
  let p = g.putProfile(name, text)
  g.exec(repro & " system adopt " & address & " --profile " & p,
         timeoutSec = 1200)

proc sha256InGuest*(g: Guest; path: string): string =
  ## The SHA-256 of a guest file, or "absent" / "link" / "dir".
  let r = g.exec("if [ -L " & path & " ]; then echo link; " &
    "elif [ -d " & path & " ]; then echo dir; " &
    "elif [ -f " & path & " ]; then sha256sum " & path & " | cut -d' ' -f1; " &
    "else echo absent; fi")
  r.stdout.strip()

proc installEquivs*(g: Guest) =
  ## ``equivs`` builds a real Debian package from a control file; it is how
  ## the gates get a package that owns a conffile of their choosing.
  discard g.run("export DEBIAN_FRONTEND=noninteractive; " &
    "apt-get install -y -qq equivs >/dev/null", timeoutSec = 1800)

proc buildEquivsPackage*(g: Guest; pkg, version: string;
                         files: seq[tuple[name, content, destDir: string]]):
    string =
  ## Build ``<pkg>_<version>_all.deb`` in the guest with ``equivs-build``
  ## and return its path. Each file is installed under ``destDir``;
  ## debhelper marks every file under ``/etc`` a conffile, which is the
  ## point: the package then owns a conffile the add-on collides with.
  let dir = "/root/fixture/" & pkg & "-" & version
  var script = "set -e\nmkdir -p " & dir & "\ncd " & dir & "\n"
  # One ``Files:`` field, one ``<file> <destination>`` per line: a second
  # ``Files:`` field would replace the first (deb-control(5) fields are
  # unique), and equivs would ship only the last file.
  var fileLines = "Files:"
  for i, f in files:
    script.add("cat > " & f.name & " <<'REPRO_FIXTURE_EOF'\n" & f.content &
               "REPRO_FIXTURE_EOF\n")
    fileLines.add((if i == 0: " " else: " ") & f.name & " " & f.destDir & "\n")
  script.add("cat > control <<'REPRO_FIXTURE_EOF'\n" &
    "Section: misc\nPriority: optional\nStandards-Version: 4.6.2\n" &
    "Package: " & pkg & "\nVersion: " & version & "\n" &
    "Maintainer: Reprobuild add-on test bed <addon@testbed.invalid>\n" &
    "Architecture: all\n" & fileLines &
    "Description: Reprobuild add-on test fixture package\n" &
    " A package the add-on's collision gates collide with.\n" &
    "REPRO_FIXTURE_EOF\n")
  script.add("equivs-build control >/dev/null 2>&1 || equivs-build control\n")
  script.add("ls " & dir & "/" & pkg & "_" & version & "_all.deb\n")
  g.run(script, timeoutSec = 900).strip()

# ---------------------------------------------------------------------------
# Hard resets and paused switches (milestone A5's crash-consistency gates).
# ---------------------------------------------------------------------------

const
  SeamDir* = "/var/lib/repro/system/addon"
    ## Where the seam build's pause control files live (``seams.nim``).

proc hardReset*(g: Guest) =
  ## QEMU ``system_reset`` through the guest's QMP socket: no shutdown, no
  ## sync, guest RAM lost. Under ``-no-reboot`` QEMU exits on it; the disk
  ## (this run's overlay) keeps exactly what reached it, and ``boot``
  ## starts the same disk again.
  when defined(gostiAvailable):
    if g.kind != gkQemu:
      raise newException(TestBedError, "a hard reset needs a QEMU guest")
    let r = g.qemu.systemReset(g.vm)
    if not r.ok:
      raise newException(TestBedError, "system_reset failed: " & r.detail)
    g.note("system_reset sent")
    if not g.waitPoweredOff(120):
      raise newException(TestBedError, "QEMU did not exit after system_reset")

proc holdWriteback*(g: Guest) =
  ## Make "not fsynced" mean "not on the disk" in this guest until its next
  ## boot, so a durability falsifier is red every time rather than when
  ## the kernel happens not to have written the data yet:
  ##
  ## - no periodic or background writeback: the flusher never wakes
  ##   (``vm.dirty_writeback_centisecs=0``), dirty data never expires
  ##   (``vm.dirty_expire_centisecs``) and the background and blocking
  ##   thresholds are far above what a switch dirties
  ##   (https://docs.kernel.org/admin-guide/sysctl/vm.html);
  ## - ext4 on the root filesystem commits its journal only when something
  ##   fsyncs (``commit=600``), and never flushes a file's data because it
  ##   was renamed over another (``noauto_da_alloc``, the heuristic that
  ##   otherwise papers over a missing fsync before a rename;
  ##   https://docs.kernel.org/admin-guide/ext4.html).
  ##
  ## With delayed allocation a file renamed into place without an fsync
  ## then reaches the disk, at the switch's next fsync of anything (which
  ## commits the journal, renames included), as an empty file. The
  ## settings are in memory only and end with the reset.
  ##
  ## On a btrfs root (the Arch guests, the Omarchy VM) the transaction
  ## commit interval is raised the same way (``commit=600``); btrfs has no
  ## ``auto_da_alloc`` to turn off, and flushes a file renamed over another
  ## itself (https://btrfs.readthedocs.io/en/latest/ch-mount-options.html),
  ## so there a missing fsync before a rename is caught less often: the
  ## durability falsifiers are run on ext4.
  let fs = g.exec("findmnt -n -o FSTYPE /").stdout.strip()
  let opts = if fs == "btrfs": "commit=600" else: "commit=600,noauto_da_alloc"
  let r = g.exec("sysctl -q -w vm.dirty_writeback_centisecs=0 " &
    "vm.dirty_expire_centisecs=360000 vm.dirty_background_ratio=90 " &
    "vm.dirty_ratio=95 && mount -o remount," & opts & " / " &
    "&& findmnt -n -o FSTYPE,OPTIONS /")
  if r.exitCode != 0 or not r.stdout.startsWith(fs) or
      fs notin ["ext4", "btrfs"] or "commit=600" notin r.stdout or
      (fs == "ext4" and "noauto_da_alloc" notin r.stdout):
    raise newException(TestBedError, "could not hold writeback back: " &
      r.stdout & r.stderr)

const PausedGroupFile* = "/root/addon/bg-apply.pgid"
  ## The process-group id of the command ``startPausedAt`` runs, recorded by
  ## the ``sh`` that ``setsid`` made its session leader.

proc startPausedAt*(g: Guest; command, point: string;
                    timeoutSec = 900): ExecOut =
  ## Start ``command`` (a guest shell command line running the seam build)
  ## in the background with the seam build's pause at ``point``, and wait
  ## until it reports it has stopped there. Returns the paused-at check
  ## (exit 0 when reached); a command that ended without reaching the
  ## point is a non-zero result carrying its log. ``resumeSwitch`` lets it
  ## continue.
  if not testSeams():
    raise newException(TestBedError, "a paused command needs the seam " &
      "build (REPRO_ADDON_TEST_SEAMS=1)")
  discard g.run("rm -f " & SeamDir & "/test-paused-at " & SeamDir &
    "/test-resume /root/addon/bg-apply.log /root/addon/bg-apply.rc; printf '%s\\n' " &
    point & " > " & SeamDir & "/test-pause-at; sync")
  # The session's group id is recorded first (``startGuestSession``'s
  # ``echo $$``), so ``killPausedCommand`` can end exactly this command.
  discard g.run("rm -f " & PausedGroupFile & "; setsid nohup sh -c 'echo $$ > " &
    PausedGroupFile & "; " & command &
    " > /root/addon/bg-apply.log 2>&1; echo $? > /root/addon/bg-apply.rc' " &
    "> /dev/null 2>&1 < /dev/null &")
  let deadline = epochTime() + timeoutSec.float
  while epochTime() < deadline:
    let r = g.exec("cat " & SeamDir & "/test-paused-at 2>/dev/null; " &
                   "cat /root/addon/bg-apply.rc 2>/dev/null")
    if r.stdout.strip() == point:
      return ExecOut(exitCode: 0, stdout: point)
    if r.stdout.strip().len > 0 and r.stdout.strip() != point:
      # The command ended (its exit code is there) without pausing.
      return ExecOut(exitCode: 1, stdout: r.stdout,
        stderr: g.exec("cat /root/addon/bg-apply.log").stdout)
    sleep(500)
  ExecOut(exitCode: 1, stderr: "the command did not reach " & point &
    " within " & $timeoutSec & " s: " &
    g.exec("cat /root/addon/bg-apply.log").stdout)

proc killPausedCommand*(g: Guest) =
  ## Kill the command ``startPausedAt`` started -- the whole process group
  ## it recorded, and nothing else (``stopGuestSession``) -- as a crash
  ## would, with no reboot: whatever it had written stays, and nothing
  ## recovers it.
  g.stopGuestSession(PausedGroupFile)

proc startSwitchPausedAt*(g: Guest; repro, name, text, point: string;
                          timeoutSec = 900): ExecOut =
  ## Start ``repro infra apply --profile <text>`` in the background with the
  ## seam build's pause at ``point``, and wait until the switch reports it
  ## has stopped there (``startPausedAt``).
  let p = g.putProfile(name, text)
  g.startPausedAt(repro & " infra apply --profile " & p, point, timeoutSec)

proc commitJournalOnly*(g: Guest) =
  ## Make ext4 commit its running journal transaction -- every rename and
  ## metadata change made so far -- without writing anyone else's file
  ## data: one fsync of a file of the gate's own. Under ``holdWriteback``
  ## nothing else commits the journal, so this is the moment a real host
  ## reaches on its own within ``commit=`` seconds (5 by default): a
  ## rename made before it is on the disk, and the renamed file's data is
  ## there only if someone fsync'd it (delayed allocation, no
  ## ``auto_da_alloc``). ``sync`` would write every dirty page and hide a
  ## missing fsync; this does not.
  let r = g.exec("dd if=/dev/zero of=/root/addon/journal-commit bs=4096 " &
    "count=1 conv=fsync status=none")
  if r.exitCode != 0:
    raise newException(TestBedError, "could not commit the journal: " &
      r.stdout & r.stderr)

proc resumeSwitch*(g: Guest; timeoutSec = 900): ExecOut =
  ## Let a paused switch continue and wait for it to end; its exit code and
  ## output are returned.
  discard g.run("touch " & SeamDir & "/test-resume")
  let deadline = epochTime() + timeoutSec.float
  while epochTime() < deadline:
    let rc = g.exec("cat /root/addon/bg-apply.rc 2>/dev/null").stdout.strip()
    if rc.len > 0:
      return ExecOut(exitCode: (try: parseInt(rc) except ValueError: 255),
        stdout: g.exec("cat /root/addon/bg-apply.log").stdout)
    sleep(500)
  ExecOut(exitCode: 255, stderr: "the resumed switch did not end in time")

proc bootHoldBeforeReboot*(g: Guest): string =
  ## What decides the boot-hold unit's next boot, read before a reboot (A9
  ## review round 20): the pending marker, the record of the switch's start
  ## holds (its kind and lines), and the ``sysinit.target.requires`` link
  ## that queues the unit.
  g.exec("ls -la /var/lib/repro/system/addon/pending /var/lib/repro/system/addon/boot-holds " &
    "2>&1; echo --- record; cat /var/lib/repro/system/addon/boot-holds 2>&1; " &
    "echo --- requires; ls -la /etc/systemd/system/sysinit.target.requires/ 2>&1; true").stdout

proc bootHoldAfterBoot*(g: Guest): string =
  ## The boot-hold unit's run this boot (A9 review round 20): whether its
  ## condition held, how its process ended and when it started, and its
  ## whole journal for the boot.
  g.exec("systemctl show -p ConditionResult -p ConditionTimestampMonotonic " &
    "-p ExecMainStatus -p ExecMainCode -p ExecMainStartTimestampMonotonic " &
    "-p ExecMainExitTimestampMonotonic -p Result -p ActiveState " &
    "repro-addon-boot-hold.service; echo --- journal; " &
    "journalctl -b -o short-monotonic --no-pager -u repro-addon-boot-hold.service; true").stdout

proc waitReasserted*(g: Guest; timeoutSec = 900): string =
  ## After a boot: wait until the re-assert unit has run, and return its
  ## journal for this boot.
  let deadline = epochTime() + timeoutSec.float
  while epochTime() < deadline:
    let st = g.exec("systemctl show -p ActiveState --value " &
                    "repro-addon-reassert.service").stdout.strip()
    if st in ["active", "failed"]: break
    sleep(1000)
  result = g.exec("journalctl -b -o cat --no-pager -u " &
                  "repro-addon-reassert.service").stdout
  # §13 decision 157: the re-assertion leaves a switch with a
  # health-checked floored unit -- its replay, or its revert to a
  # generation with one -- to repro-addon-boot-confirm.service, after it.
  # The boot's recovery is over only when that unit has run too; its
  # journal follows the re-assertion's.
  if "left to repro-addon-boot-confirm.service" in result:
    while epochTime() < deadline:
      let st = g.exec("systemctl show -p ActiveState -p ExecMainExitTimestampMonotonic " &
                      "-p ConditionResult -p ConditionTimestampMonotonic " &
                      "repro-addon-boot-confirm.service").stdout
      if "ActiveState=failed" in st or ("ActiveState=active" in st and
          "ExecMainExitTimestampMonotonic=0" notin st) or
          ("ConditionResult=no" in st and "ConditionTimestampMonotonic=0" notin st):
        break
      sleep(1000)
    result.add(g.exec("journalctl -b -o cat --no-pager -u " &
                      "repro-addon-boot-confirm.service").stdout)
  if testSeams():
    # A hard reset can bring back a seam control file the paused switch had
    # already consumed: its unlink is not fsynced (the seam must not sync,
    # see seams.nim), and a reset that lands before the journal commits it
    # resurrects ``test-pause-at``. The recovery ignores it (its points are
    # ``replay:``-prefixed), but the next forward switch would match it and
    # wait for a resume nobody sends. Measured on ubuntu-24.04-amd64: the
    # ``back to A`` apply after the ``step-1`` reset paused at ``step-1``.
    # The controls belong to the gate, so the gate clears them once the
    # boot's recovery is over.
    discard g.run("rm -f " & SeamDir & "/test-pause-at " & SeamDir &
      "/test-paused-at " & SeamDir & "/test-resume " & SeamDir &
      "/test-pause-recovery; sync")

proc hardResetAfterSettle*(g: Guest; settleSec = 8) =
  ## Hard-reset a guest whose switch is paused, after ``settleSec``: long
  ## enough for ext4's journal (committed every 5 s) to make the switch's
  ## renames durable, too short for the kernel's writeback (dirty data
  ## older than 30 s) to have written file contents nobody fsynced. A
  ## missing fsync shows in exactly this window -- the file is renamed into
  ## place on disk, its bytes are not -- which is why the gate waits for it
  ## rather than resetting at once (when nothing at all has reached the
  ## disk and a missing fsync would look like a clean earlier state).
  sleep(settleSec * 1000)
  g.hardReset()

proc rolledBackRecords*(g: Guest): int =
  ## How many `rolled-back` records the generations' apply logs hold.
  let r = g.exec("cat /var/lib/repro/system/generations/*/log/apply.log " &
                 "2>/dev/null | grep -a -o rolled-back | wc -l")
  try: parseInt(r.stdout.strip()) except ValueError: -1

proc addKernelCmdline*(g: Guest; args: string; timeoutSec = 900) =
  ## Boot the guest's kernel with ``args`` appended to its command line from
  ## the next boot on: a GRUB drop-in (``/etc/default/grub.d``, read by
  ## ``update-grub`` on every base of the matrix) and ``update-grub``. The
  ## caller reboots.
  discard g.run("mkdir -p /etc/default/grub.d && printf '%s\\n' " &
    quoteShell("GRUB_CMDLINE_LINUX=\"$GRUB_CMDLINE_LINUX " & args & "\"") &
    " > /etc/default/grub.d/99-repro-addon-testbed.cfg && update-grub " &
    ">/dev/null 2>&1", timeoutSec = timeoutSec)

proc rebootGuest*(g: Guest; timeoutSec = 600) =
  ## A clean reboot (QEMU runs with -no-reboot: the process ends and the
  ## same disk is booted again).
  discard g.exec(RebootCommand, timeoutSec = 30)
  discard g.waitPoweredOff(timeoutSec)
  g.boot()

# ---------------------------------------------------------------------------
# Whether a unit ran, from its journal (A13 round 6).
# ---------------------------------------------------------------------------

proc journalStarted*(journal, unit: string): bool =
  ## Whether the journal of ``unit`` shows any start of it (a "Starting" or
  ## "Started" line that is not a skipped start): what a gate asserts was
  ## never there for a unit that must not start.
  for l in journal.splitLines():
    if unit in l and ("Started " in l or "Starting " in l) and "skipped" notin l:
      return true
  false

proc lastStart(lines: seq[string]): int =
  result = -1
  for k, l in lines:
    if ("Started " in l or "Starting " in l) and "skipped" notin l: result = k

proc unitLines(journal, unit: string): seq[string] =
  for l in journal.splitLines():
    if unit in l: result.add(l)

proc failedLine(l: string): bool =
  "Failed with result" in l or "Failed to start" in l or
    ("Main process exited" in l and "status=0/" notin l) or
    ("Control process exited" in l and "status=0/" notin l)

proc journalFailedAfterStart*(journal, unit: string): bool =
  ## Whether the journal of ``unit`` shows a failure after its last start
  ## ("Failed with result", "Failed to start", a main or control process
  ## exiting with a status other than 0).
  let lines = unitLines(journal, unit)
  let last = lastStart(lines)
  if last < 0: return false
  for l in lines[last .. ^1]:
    if failedLine(l): return true
  false

proc journalRan*(journal, unit: string): bool =
  ## Whether the journal of ``unit`` (``journalctl -b -u <unit>``, oldest
  ## first) shows its last start run to completion: a "Started"/"Starting"
  ## line, then "Deactivated successfully", and no failure after the start.
  ## A "Started" line is not a run: for a ``Type=simple`` unit systemd logs
  ## it at fork, before an exec or namespace failure (226/NAMESPACE, A13
  ## round 6) is reported (A13 review round 7, finding 4). A unit that is
  ## still running has not completed: its evidence is the marker its
  ## command writes (``unitRan``). A unit only ever "skipped" (a start
  ## condition unmet) did not run. ``systemctl show`` cannot say this: once
  ## a unit that ran is inactive and unreferenced, systemd unloads it, and a
  ## fresh load reports every runtime property zero (measured, debian-13,
  ## A13 round 6).
  let lines = unitLines(journal, unit)
  let last = lastStart(lines)
  if last < 0: return false
  var completed = false
  for l in lines[last .. ^1]:
    if failedLine(l): return false
    if "Deactivated successfully" in l: completed = true
  completed

const
  CapturedNeverStarted = """
[  248.692251] addon-tb systemd[1]: eth-r4-host.service - A13 round-4 probe skipped, unmet condition check ConditionPathExists=!/
"""
    ## Captured, debian-13 (A13 round 6): a unit held, never started.
  CapturedStartedFailed = """
[  281.483513] addon-tb systemd[1]: eth-r6-exec.service - A13 round-5 probe skipped, unmet condition check ConditionPathExists=!/
[  281.803476] addon-tb systemd[1]: Starting eth-r6-exec.service - A13 round-5 probe...
[  281.837865] addon-tb (true)[6284]: eth-r6-exec.service: Failed to set up mount namespacing: /var/lib/a13-r5: No such file or directory
[  281.837893] addon-tb (true)[6284]: eth-r6-exec.service: Failed at step NAMESPACE spawning /bin/true: No such file or directory
[  281.838693] addon-tb systemd[1]: eth-r6-exec.service: Control process exited, code=exited, status=226/NAMESPACE
[  281.838751] addon-tb systemd[1]: eth-r6-exec.service: Failed with result 'exit-code'.
[  281.838875] addon-tb systemd[1]: Failed to start eth-r6-exec.service - A13 round-5 probe.
"""
    ## Captured, debian-13 (A13 round 6): a unit started that failed.
  CapturedRan = """
[  265.228332] addon-tb systemd[1]: eth-r4-host.service - A13 round-4 probe skipped, unmet condition check ConditionPathExists=!/
[  265.749769] addon-tb systemd[1]: Started eth-r4-host.service - A13 round-4 probe.
[  265.821244] addon-tb systemd[1]: eth-r4-host.service: Deactivated successfully.
"""
    ## Captured, debian-13 (A13 round 6): a unit held, then started by the
    ## apply after its check, ran and exited 0.
  CapturedStartedOnly = """
[  265.749769] addon-tb systemd[1]: Started eth-r4-host.service - A13 round-4 probe.
"""
    ## A ``Type=simple`` unit read right after its fork: "Started" and
    ## nothing yet (A13 review round 7, finding 4).
  CapturedStartedThenNamespace = """
[  281.803476] addon-tb systemd[1]: Started eth-r4-host.service - A13 round-4 probe.
[  281.837865] addon-tb (sh)[6284]: eth-r4-host.service: Failed to set up mount namespacing: /var/lib/a13-r4: No such file or directory
[  281.838693] addon-tb systemd[1]: eth-r4-host.service: Main process exited, code=exited, status=226/NAMESPACE
[  281.838751] addon-tb systemd[1]: eth-r4-host.service: Failed with result 'exit-code'.
"""
    ## A ``Type=simple`` unit whose namespace set-up failed after its
    ## "Started" line.

static:
  # The checks' negative and positive controls, on captured journals: they
  # cannot pass a unit that never started or one that failed, nor miss a
  # start.
  doAssert not journalRan(CapturedNeverStarted, "eth-r4-host.service")
  doAssert not journalRan(CapturedStartedFailed, "eth-r6-exec.service")
  doAssert journalRan(CapturedRan, "eth-r4-host.service")
  doAssert not journalRan(CapturedStartedOnly, "eth-r4-host.service")
  doAssert not journalRan(CapturedStartedThenNamespace, "eth-r4-host.service")
  doAssert journalFailedAfterStart(CapturedStartedThenNamespace, "eth-r4-host.service")
  doAssert journalFailedAfterStart(CapturedStartedFailed, "eth-r6-exec.service")
  doAssert not journalFailedAfterStart(CapturedRan, "eth-r4-host.service")
  doAssert not journalFailedAfterStart(CapturedStartedOnly, "eth-r4-host.service")
  doAssert not journalStarted(CapturedNeverStarted, "eth-r4-host.service")
  doAssert journalStarted(CapturedStartedFailed, "eth-r6-exec.service")
  doAssert journalStarted(CapturedRan, "eth-r4-host.service")

