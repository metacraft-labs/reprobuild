## The ``repro-addon`` userdata of a snapper snapshot (spec
## ReproOS-Add-On-Mode §7.2, §12.2; §13 decision 100): the one reader of a
## snapshot's ``info.xml``. The switch's root snapshot
## (``repro_addon/root_snapshot``) deletes by what it returns, and the
## ``btrfs-subvolumes`` fingerprint (``repro_addon/fingerprint``) leaves out
## the snapshots it finds no key in, so the two must read an ``info.xml``
## the same way: a snapshot one called the add-on's and the other did not
## would be deleted while the fingerprint ignored it, or recorded as a
## foreign subvolume while the add-on owned it. (What each does with an
## ``info.xml`` it cannot read at all is its own: the fingerprint fails,
## the snapshot listing leaves the snapshot out.)
##
## It is a module of its own because the fingerprint cannot import
## ``root_snapshot`` (which imports preflight, which fingerprints).
##
## References: snapper(8) ``--userdata``; snapper writes each pair as
## ``<userdata><key>K</key><value>V</value></userdata>``.

import std/strutils

const
  SnapperUserdataKey* = "repro-addon"
    ## The userdata key every add-on snapshot carries (§7.2).

proc snapperUserdataValue*(infoXml: string): tuple[found: bool; value: string] =
  ## The value of the ``repro-addon`` userdata in a snapshot's ``info.xml``
  ## (snapper writes each pair as ``<userdata><key>K</key><value>V</value>
  ## </userdata>``); ``found`` false when the snapshot has none.
  for chunk in infoXml.split("<userdata>")[1 .. ^1]:
    let e = chunk.find("</userdata>")
    let body = if e >= 0: chunk[0 ..< e] else: chunk
    let ks = body.find("<key>")
    let ke = body.find("</key>")
    if ks < 0 or ke < ks: continue
    if body[ks + 5 ..< ke].strip() != SnapperUserdataKey: continue
    let vs = body.find("<value>")
    let ve = body.find("</value>")
    if vs >= 0 and ve > vs:
      return (true, body[vs + 7 ..< ve].strip())
    return (true, "")
  (false, "")
