## The account a systemd service will run as, resolved the way systemd
## resolves it -- one resolver for every check that judges a unit's
## account (the add-on's floor, the carried-state reach analysis).
##
## What systemd does, and so what this module models
## (systemd.exec(5) ``User=``, ``Group=``, ``SupplementaryGroups=``,
## ``DynamicUser=``; systemd.unit(5) "Specifiers"):
##
## - ``User=`` empty: the system manager runs the service as ``root``.
##   ``Group=`` empty: the user's primary group.
## - Specifiers are expanded first. For the system manager ``%U`` and ``%G``
##   are ``0``, ``%u`` and ``%g`` are ``root``; ``%i``/``%I`` are the
##   instance name, ``%n``/``%N``/``%p``/``%P``/``%j``/``%J`` parts of the
##   unit name, ``%%`` a ``%``. A template's own file (``foo@.service``)
##   names no instance: any instance can be started (``[Install]
##   DefaultInstance=`` only picks the one enabled), so an instance
##   specifier there does not resolve. Any other specifier, and any ``$``,
##   does not resolve.
## - ``DynamicUser=yes``: "If a statically allocated user or group of the
##   configured name already exists, it is used and no dynamic user/group
##   is allocated." That holds for ``Group=`` as well as ``User=``; with
##   ``User=`` empty the name is the unit's own (without its suffix), and
##   with ``Group=`` empty the group is named like the user. ``root``
##   always exists, so ``DynamicUser=yes`` with ``User=root`` runs as uid 0.
## - A name resolves through the account databases: another name with uid
##   0 (``toor``) is root; a user's ``/etc/group`` memberships are groups it
##   holds whatever ``SupplementaryGroups=`` says.
##
## Nothing here guesses. A name, id or group the lookup cannot resolve is
## reported in ``unknown``; a caller must treat a non-empty ``unknown`` as
## a refusal, never as "not root". Ids an account will get at creation from
## the system range (``useradd -r``, ``systemd-sysusers`` without a pinned
## id) are ``AllocatedId``, and a dynamic user's or group's id is
## ``DynamicId`` (61184-65519): neither is ever 0.

import std/[json, os, posix, sets, strutils, tables]

import ./profile
from ./service_floor import DynamicUserRefusedGroups

const AccountMutation {.strdefine: "reproAddonMutation".} = ""
  ## ``account-as-written`` (falsifying build, ``repro_addon/mutations``):
  ## the account taken as written -- no specifiers, no static account under
  ## ``DynamicUser=yes``, no uid alias, no group memberships.

const
  UnknownId* = -1    ## not resolvable: a refusal for the caller
  AllocatedId* = -2  ## allocated at creation from the system range, never 0
  DynamicId* = -3    ## a dynamic user's or group's id, never 0

type
  AccountLookup* = object
    ## The account databases a resolution reads. Every proc returns
    ## ``UnknownId`` (or an empty result) for what it does not know.
    uidOf*: proc (name: string): int {.closure.}
      ## A user's uid by name.
    primaryGidOf*: proc (name: string): int {.closure.}
      ## A user's primary gid by name.
    gidOf*: proc (name: string): int {.closure.}
      ## A group's gid by name.
    groupsOf*: proc (name: string): seq[int] {.closure.}
      ## The gids of the groups that list the user as a member
      ## (``/etc/group``'s fourth field).
    userOfUid*: proc (uid: int): string {.closure.}
      ## A user's name by uid ("" when there is none).
    authoritative*: bool
      ## A name this lookup does not know does not exist on the host. Only
      ## then may ``DynamicUser=yes`` with a name it does not know be taken
      ## as a dynamic user; otherwise that name is unresolved (systemd asks
      ## NSS, which can know accounts the files do not: nss-systemd's
      ## userdb records, LDAP, SSSD).

  ResolvedAccount* = object
    ## The account a service runs as.
    user*: string             ## the user's name, or its uid as text
    uid*: int                 ## its uid (``AllocatedId``, ``DynamicId``, ``UnknownId``)
    dynamicUser*: bool        ## a dynamic user is allocated
    group*: string            ## the primary group's name, or its gid as text
    primaryGid*: int
    dynamicGroup*: bool       ## a dynamic group is allocated
    supplementaryGids*: seq[int]  ## from ``SupplementaryGroups=``
    memberGids*: seq[int]     ## the user's ``/etc/group`` memberships
    unknown*: seq[string]     ## what did not resolve (a refusal)

proc known*(a: ResolvedAccount): bool = a.unknown.len == 0
  ## Whether every part of the account resolved.

proc allGids*(a: ResolvedAccount): seq[int] =
  ## Every gid the service's processes hold: the primary group, the
  ## supplementary groups and the user's memberships.
  result.add(a.primaryGid)
  for g in a.supplementaryGids: result.add(g)
  for g in a.memberGids: result.add(g)

proc userIsRoot*(a: ResolvedAccount): bool = a.uid == 0
  ## The service runs as uid 0. Meaningful only when ``known``.

proc groupIsRoot*(a: ResolvedAccount): bool = 0 in a.allGids
  ## The service holds gid 0. Meaningful only when ``known``.

proc unitParts(unit: string): tuple[prefix, instance, suffix: string;
                                     isTemplate: bool] =
  ## ``foo@bar.service`` -> ("foo", "bar", "service", false);
  ## ``foo@.service`` -> ("foo", "", "service", true).
  let dot = unit.rfind('.')
  let stem = if dot > 0: unit[0 ..< dot] else: unit
  result.suffix = if dot > 0: unit[dot + 1 .. ^1] else: ""
  let at = stem.find('@')
  if at < 0:
    result.prefix = stem
  else:
    result.prefix = stem[0 ..< at]
    result.instance = stem[at + 1 .. ^1]
    result.isTemplate = result.instance.len == 0

proc expandSpecifiers*(value, unit: string; ok: var bool): string =
  ## ``value`` with the specifiers systemd expands in an account setting
  ## of ``unit``, for the system manager. ``ok`` is false when one does not
  ## resolve (see the module header).
  ok = true
  when AccountMutation == "account-as-written":
    return value
  if '$' in value:
    ok = false
    return value
  let u = unitParts(unit)
  let stem = if u.instance.len > 0: u.prefix & "@" & u.instance else: u.prefix
  var i = 0
  while i < value.len:
    let c = value[i]
    if c != '%':
      result.add(c)
      inc i
      continue
    if i + 1 >= value.len:
      ok = false
      return
    let s = value[i + 1]
    i += 2
    case s
    of '%': result.add('%')
    of 'U', 'G': result.add("0")
    of 'u', 'g': result.add("root")
    of 'n': result.add(unit)
    of 'N': result.add(stem)
    of 'p', 'P': result.add(u.prefix)
    of 'j', 'J':
      let d = u.prefix.rfind('-')
      result.add(if d >= 0: u.prefix[d + 1 .. ^1] else: u.prefix)
    of 'i', 'I':
      if u.instance.len == 0:
        ok = false
        return
      result.add(u.instance)
    else:
      ok = false
      return
  # An unescaped specifier (%I, %P, %J) differs from the escaped one only
  # where the name holds a "\x.." escape; such a name is not resolved.
  if '\\' in result: ok = false

proc isNumericId(v: string): bool =
  v.len > 0 and v.allCharsInSet(Digits)

proc resolveServiceAccount*(user, group, supplementaryGroups: string;
                            dynamicUser: bool; unitName: string;
                            lookup: AccountLookup): ResolvedAccount =
  ## The account ``unitName`` runs as with these settings (their values
  ## after systemd's last-assignment-wins, unexpanded). See the module
  ## header for the rules.
  when AccountMutation == "account-as-written":
    # FALSIFYING MUTATION: round 3's reading. Under DynamicUser=yes the
    # account is not looked at at all -- a dynamic user and a dynamic group,
    # whatever User= and Group= say -- and otherwise only "", "root" and "0"
    # are root (below).
    if dynamicUser:
      return ResolvedAccount(user: user, uid: DynamicId, dynamicUser: true,
        group: group, primaryGid: DynamicId, dynamicGroup: true)
  var ok: bool
  var u = expandSpecifiers(user.strip(), unitName, ok)
  if not ok:
    result.unknown.add("User=" & user & " (a specifier that does not resolve)")
  var g = expandSpecifiers(group.strip(), unitName, ok)
  if not ok:
    result.unknown.add("Group=" & group & " (a specifier that does not resolve)")
  let parts = unitParts(unitName)
  # With User= empty under DynamicUser=yes systemd names the account after
  # the unit's prefix (``user_from_unit_name()`` uses
  # ``unit_name_to_prefix()``): ``root@x.service`` runs as ``root``.
  # The falsifying builds name it after the prefix and the instance
  # (``-without-live-check``: the conversion gate's, with a full apply's
  # live cross-check off as well).
  let unitStem = when AccountMutation in ["account-dynamic-name-from-stem",
                    "account-dynamic-name-from-stem-without-live-check"]:
                   (if parts.instance.len > 0: parts.prefix & "@" & parts.instance
                    else: parts.prefix)
                 else: parts.prefix

  # --- The user.
  proc staticUid(name: string): int =
    if isNumericId(name): return parseInt(name)
    if name == "root": return 0
    when AccountMutation == "account-as-written":
      return UnknownId
    lookup.uidOf(name)
  let dynName = if u.len > 0: u else: unitStem
  when AccountMutation == "account-as-written":
    let dynamicUserNow = dynamicUser
  else:
    let dynamicUserNow = dynamicUser and staticUid(dynName) == UnknownId
    if dynamicUserNow and not lookup.authoritative and
        AccountMutation != "account-nss-unread":
      result.unknown.add("User=" & dynName & " under DynamicUser=yes: not " &
        "known here, and this host's accounts are not all known (NSS " &
        "sources beyond files and userdb), so it may be a static account")
  if dynamicUserNow:
    result.dynamicUser = true
    result.user = if u.len > 0: u else: unitStem
    result.uid = DynamicId
  else:
    let name = if u.len > 0: u elif dynamicUser: unitStem else: "root"
    result.user = name
    result.uid = staticUid(name)
    when AccountMutation == "account-as-written":
      # Round 3's reading: only "", "root" and "0" are root; any other
      # name is someone else, resolved or not.
      if result.uid == UnknownId: result.uid = AllocatedId
    if result.uid == UnknownId:
      result.unknown.add("User=" & name & " (no such account here or in " &
        "the profile)")

  # --- The primary group.
  proc staticGid(name: string): int =
    if isNumericId(name): return parseInt(name)
    if name == "root": return 0
    when AccountMutation == "account-as-written":
      return UnknownId
    lookup.gidOf(name)
  if g.len > 0:
    let gid = staticGid(g)
    result.group = g
    if gid == UnknownId and dynamicUser:
      # A group of that name does not exist: a dynamic one is allocated --
      # provided the lookup knows every group on the host.
      result.dynamicGroup = true
      result.primaryGid = DynamicId
      if not lookup.authoritative and AccountMutation != "account-nss-unread":
        result.unknown.add("Group=" & g & " under DynamicUser=yes: not known " &
          "here, and this host's groups are not all known")
    else:
      result.primaryGid = gid
      when AccountMutation == "account-as-written":
        if result.primaryGid == UnknownId: result.primaryGid = AllocatedId
      if result.primaryGid == UnknownId:
        result.unknown.add("Group=" & g & " (no such group here or in the " &
          "profile)")
  elif result.dynamicUser:
    # The group is named like the user; a static one of that name is used.
    result.group = result.user
    let gid = staticGid(result.user)
    if gid == UnknownId:
      result.dynamicGroup = true
      result.primaryGid = DynamicId
      if not lookup.authoritative and AccountMutation != "account-nss-unread":
        result.unknown.add("the group " & result.user & " under " &
          "DynamicUser=yes: not known here, and this host's groups are not " &
          "all known")
    else:
      result.primaryGid = gid
  else:
    # The user's primary group.
    if result.uid == 0 and (result.user == "root" or result.user == "0"):
      result.group = "root"
      result.primaryGid = 0
    else:
      var name = result.user
      if isNumericId(name):
        name = if result.uid >= 0: lookup.userOfUid(result.uid) else: ""
      when AccountMutation == "account-as-written":
        result.primaryGid = AllocatedId
      else:
        result.primaryGid =
          if name.len > 0: lookup.primaryGidOf(name) else: UnknownId
      result.group = $result.primaryGid
      if result.primaryGid == UnknownId and result.uid != UnknownId:
        result.unknown.add("the primary group of " & result.user &
          " (not known here or in the profile)")

  # --- Supplementary groups and memberships.
  for w in supplementaryGroups.splitWhitespace():
    var okW: bool
    let name = expandSpecifiers(w, unitName, okW)
    if not okW:
      result.unknown.add("SupplementaryGroups=" & w & " (a specifier that " &
        "does not resolve)")
      continue
    let gid = staticGid(name)
    if gid == UnknownId:
      result.unknown.add("SupplementaryGroups=" & name & " (no such group " &
        "here or in the profile)")
    result.supplementaryGids.add(gid)
  when AccountMutation != "account-as-written":
    if not result.dynamicUser and result.uid != UnknownId:
      var name = result.user
      if isNumericId(name):
        name = if result.uid >= 0: lookup.userOfUid(result.uid) else: ""
      if name.len > 0:
        for gid in lookup.groupsOf(name): result.memberGids.add(gid)

proc dynamicUserName*(user, unitName: string; ok: var bool): string =
  ## The account name systemd gives ``unitName`` under ``DynamicUser=yes``:
  ## ``User=`` with its specifiers expanded, or the unit's prefix when it is
  ## empty (``user_from_unit_name()``). ``ok`` is false when a specifier
  ## does not resolve.
  let u = expandSpecifiers(user.strip(), unitName, ok)
  if u.len > 0: u else: unitParts(unitName).prefix

proc profileGroupNames*(p: SystemProfile): seq[string] =
  ## The groups the profile ``p`` declares by name: each ``passwd.group``
  ## and each ``linux.sysusersEntry`` of kind ``group``; a user's own group
  ## is not one of them, a ``passwd.group`` of that name is. Declaring a
  ## group does not create it: the add-on adopts one the host already has.
  ## Those it created are the groups a ``DynamicUser=yes`` unit may hold on
  ## the host (``dynamicUserAccountProblems``'s ``createdGroups``).
  for r in p.resources:
    let n = case r.kind
            of srkPasswdGroup: r.pgName
            of srkLinuxSysusersEntry: (if r.seKind == "group": r.seName else: "")
            else: ""
    if n.len > 0 and n notin result: result.add(n)

proc dynamicUserAccountProblems*(user, group, supplementaryGroups,
                                 unitName: string;
                                 lookup: AccountLookup;
                                 createdGroups: openArray[string] = [];
                                 existingGroupsRefused = false;
                                 reservedNames: openArray[string] = []):
                                 seq[string] =
  ## Why a unit that runs with ``DynamicUser=yes`` and these settings (their
  ## values after systemd's last-assignment-wins, unexpanded) does not get
  ## a fresh, unprivileged account, one line each; empty when it does.
  ## ``DynamicUser=yes`` reads as "an account of its own, holding nothing",
  ## but systemd uses a static user or group of the configured name when
  ## one exists (see the module header), and grants ``Group=`` and
  ## ``SupplementaryGroups=`` to the dynamic account as written. So under
  ## it:
  ##
  ## - the user systemd picks -- ``User=``, or the unit's prefix when it is
  ##   empty -- may not be an existing account: ``root``, a uid, or any
  ##   name ``lookup`` knows;
  ## - ``Group=`` (or, when it is empty, the group named like the user) and
  ##   every ``SupplementaryGroups=`` entry may not be a group of
  ##   ``DynamicUserRefusedGroups``, by name or by a gid ``lookup`` gives
  ##   one of them, nor a group by number;
  ## - with ``existingGroupsRefused`` (the host's databases, where every
  ##   group is known), no group ``lookup`` knows at all, unless the add-on
  ##   created it for the profile (``createdGroups``: a ``passwd.group`` or
  ##   sysusers group the host did not have before the add-on made it; one
  ##   the host already had, which the add-on adopted, is an existing
  ##   group): the groups a dynamic account may hold are a name the host
  ##   does not have (a dynamic group, for ``Group=``) and those the add-on
  ##   created. At parse time the profile alone is known, so the list
  ##   decides there and the host's groups are judged when the switch
  ##   checks the units;
  ## - neither the user nor a group may be one of ``reservedNames``: the
  ##   dynamic users of other units (systemd gives every unit that names
  ##   the same dynamic user or group the same id, and with it that unit's
  ##   files);
  ## - a specifier that does not resolve is refused, since it may name
  ##   either.
  ##
  ## The caller decides that ``DynamicUser=yes`` applies. No exception
  ## lifts these, the whole-floor waiver included: a waiver takes the
  ## floor's settings off a unit, and a unit that needs an existing account
  ## or one of these groups names a static ``User=`` instead.
  let allowed = @createdGroups
  let reserved = @reservedNames
  var ok: bool
  let name = dynamicUserName(user, unitName, ok)
  if not ok:
    return @["DynamicUser=yes with User=" & user & ": a specifier systemd " &
      "cannot resolve for " & unitName & " may name an existing account"]
  let shown = if user.strip().len > 0: "User=" & user
              else: "no User= (systemd names the account " & name & ")"
  if name in reserved:
    result.add("DynamicUser=yes with " & shown & " takes " & name & ", the " &
      "dynamic user of another unit, and would share its uid and files")
  elif name == "root" or isNumericId(name) or lookup.uidOf(name) != UnknownId:
    result.add("DynamicUser=yes with " & shown & " runs as the existing " &
      "account " & name & ", not a dynamic one")
  var refusedGids = initHashSet[int]()
  refusedGids.incl(0)
  for n in DynamicUserRefusedGroups:
    let gid = if isNumericId(n): parseInt(n) else: lookup.gidOf(n)
    if gid >= 0: refusedGids.incl(gid)
  proc judge(what, g: string; res: var seq[string]) =
    ## ``g``: the group's name, specifiers expanded.
    if isNumericId(g):
      res.add("DynamicUser=yes with " & what & ": a group by number is a " &
        "static group, which may be a privileged one")
    elif g in DynamicUserRefusedGroups:
      res.add("DynamicUser=yes with " & what & " holds the privileged " &
        "group " & g)
    elif g in reserved:
      res.add("DynamicUser=yes with " & what & " holds " & g & ", the " &
        "dynamic group of another unit, and would share its files")
    else:
      let gid = lookup.gidOf(g)
      if gid >= 0 and gid in refusedGids:
        res.add("DynamicUser=yes with " & what & " holds the privileged " &
          "group " & g)
      elif existingGroupsRefused and gid >= 0 and g notin allowed:
        res.add("DynamicUser=yes with " & what & " holds the existing " &
          "group " & g & " (gid " & $gid & "); a dynamic account may hold " &
          "only a group the add-on created for the profile or a name the " &
          "host does not have")
  proc judgeSetting(key, value: string; res: var seq[string]) =
    var okG: bool
    let g = expandSpecifiers(value, unitName, okG)
    if not okG:
      res.add("DynamicUser=yes with " & key & "=" & value & ": a specifier " &
        "systemd cannot resolve for " & unitName & " may name a privileged " &
        "group")
    else:
      judge(key & "=" & g, g, res)
  if group.strip().len > 0:
    judgeSetting("Group", group.strip(), result)
  else:
    # systemd names the group like the user, and uses a static group of
    # that name when one exists.
    judge("no Group= (systemd names the group " & name & ")", name, result)
  for w in supplementaryGroups.splitWhitespace():
    judgeSetting("SupplementaryGroups", w, result)

# ---------------------------------------------------------------------------
# The lookup of a host, and of the accounts a profile creates on it.
# ---------------------------------------------------------------------------

proc parseId(v: string): int =
  if isNumericId(v): parseInt(v) else: UnknownId

proc readAccountFile(root, file: string): seq[seq[string]] =
  ## The colon-separated records of ``<root>/etc/<file>``; none when the
  ## file is missing.
  let f = (if root == "/" or root.len == 0: "" else: root.strip(
    leading = false, chars = {'/'})) & "/etc/" & file
  if not fileExists(f): return
  for line in readFile(f).splitLines():
    if line.len == 0 or line[0] == '#': continue
    result.add(line.split(':'))

const
  UserdbDirs = ["/etc/userdb", "/run/userdb", "/run/host/userdb",
                "/usr/local/lib/userdb", "/usr/lib/userdb"]
    ## Where nss-systemd reads JSON user and group records
    ## (https://systemd.io/USER_GROUP_API/, "Drop-in JSON records";
    ## nss-systemd(8)).
  CoveredNssSources = ["files", "systemd"]
    ## The NSS sources this lookup reads in full: the account files (and,
    ## on the live root, libc's lookups) and nss-systemd's userdb records.

proc rootedPath(root, path: string): string =
  (if root == "/" or root.len == 0: "" else: root.strip(leading = false,
    chars = {'/'})) & path

proc userdbRecords(root: string; ok: var bool): tuple[users, groups: seq[seq[string]]] =
  ## The userdb drop-in records under ``root`` as passwd/group-like rows
  ## (name, x, id, gid / name, x, gid, members). ``ok`` is false when a
  ## record could not be read.
  for d in UserdbDirs:
    let dir = rootedPath(root, d)
    if not dirExists(dir): continue
    for kind, f in walkDir(dir):
      let isUser = f.endsWith(".user")
      if not isUser and not f.endsWith(".group"): continue
      try:
        let j = parseJson(readFile(f))
        if isUser:
          let name = j{"userName"}.getStr()
          let uid = j{"uid"}.getInt(-1)
          let gid = j{"gid"}.getInt(uid)
          if name.len == 0 or uid < 0: ok = false; continue
          var groups: seq[string]
          for g in j{"memberOf"}.getElems(): groups.add(g.getStr())
          result.users.add(@[name, "x", $uid, $gid, groups.join(",")])
        else:
          let name = j{"groupName"}.getStr()
          let gid = j{"gid"}.getInt(-1)
          if name.len == 0 or gid < 0: ok = false; continue
          var members: seq[string]
          for m in j{"members"}.getElems(): members.add(m.getStr())
          result.groups.add(@[name, "x", $gid, members.join(",")])
      except CatchableError:
        ok = false

proc nssCovered(root: string): bool =
  ## Whether ``<root>/etc/nsswitch.conf`` names, for both ``passwd`` and
  ## ``group``, only sources this lookup reads in full. A missing file, or
  ## a line that names another source (``ldap``, ``sss``, ``winbind``), is
  ## not covered.
  let f = rootedPath(root, "/etc/nsswitch.conf")
  if not fileExists(f): return false
  var seen = 0
  for raw in readFile(f).splitLines():
    let line = raw.split('#')[0].strip()
    let c = line.find(':')
    if c < 0: continue
    let db = line[0 ..< c].strip()
    if db notin ["passwd", "group"]: continue
    inc seen
    for w in line[c + 1 .. ^1].splitWhitespace():
      if w.startsWith("["): continue        # an action, [NOTFOUND=return]
      if w notin CoveredNssSources: return false
  seen == 2

proc accountLookupOf(passwd, group: seq[seq[string]];
                     p: SystemProfile): AccountLookup =
  ## The lookup over ``passwd`` and ``group`` records (a host's, or none)
  ## and the accounts ``p`` creates; see ``hostAccountLookup``.
  var uids = initTable[string, int]()
  var pgids = initTable[string, int]()
  var gids = initTable[string, int]()
  var members = initTable[string, seq[int]]()
  var names = initTable[int, string]()
  var memberOfNames: seq[(string, string)]
  for f in passwd:
    if f.len < 4: continue
    let uid = parseId(f[2])
    if f[0] notin uids: uids[f[0]] = uid
    if f[0] notin pgids: pgids[f[0]] = parseId(f[3])
    if uid >= 0 and uid notin names: names[uid] = f[0]
    # A userdb record's memberOf (rows built by ``userdbRecords``).
    if f.len == 5 and f[1] == "x" and f[4].len > 0:
      for g in f[4].split(','): memberOfNames.add((f[0], g))
  for f in group:
    if f.len < 3: continue
    let gid = parseId(f[2])
    if f[0] notin gids: gids[f[0]] = gid
    if f.len >= 4:
      for m in f[3].split(','):
        if m.len > 0: members.mgetOrPut(m, @[]).add(gid)
  for (u, g) in memberOfNames:
    members.mgetOrPut(u, @[]).add(gids.getOrDefault(g, UnknownId))
  # The profile's accounts, after the host's (which win).
  var hostUsers = initHashSet[string]()
  for k in uids.keys: hostUsers.incl(k)
  var hostGroups = initHashSet[string]()
  for k in gids.keys: hostGroups.incl(k)
  for r in p.resources:
    case r.kind
    of srkLinuxSysusersEntry:
      let id = r.seId.strip()
      if r.seKind == "group":
        if r.seName notin hostGroups:
          gids[r.seName] = if id.len == 0 or id == "-": AllocatedId
                           else: parseId(id)
      elif r.seName notin hostUsers:
        # sysusers.d(5): "-", a uid, "uid:gid" or "uid:group", or a path.
        if id.len == 0 or id == "-":
          uids[r.seName] = AllocatedId
          pgids[r.seName] = AllocatedId
        elif ':' in id:
          let s = id.split(':', maxsplit = 1)
          uids[r.seName] = parseId(s[0])
          pgids[r.seName] = if isNumericId(s[1]): parseInt(s[1])
                            elif s[1] == "root": 0
                            else: gids.getOrDefault(s[1], UnknownId)
        else:
          uids[r.seName] = parseId(id)
          pgids[r.seName] = parseId(id)
        if r.seName notin hostGroups and r.seName notin gids:
          gids[r.seName] = pgids[r.seName]
        if uids[r.seName] >= 0: names[uids[r.seName]] = r.seName
    of srkPasswdGroup:
      if r.pgName notin hostGroups:
        gids[r.pgName] = if r.pgGid.len == 0: AllocatedId else: parseId(r.pgGid)
      for m in r.pgMembers:
        members.mgetOrPut(m, @[]).add(gids.getOrDefault(r.pgName, UnknownId))
    of srkPasswdUser:
      if r.puName notin hostUsers:
        uids[r.puName] = AllocatedId
        pgids[r.puName] = AllocatedId
        if r.puName notin gids: gids[r.puName] = AllocatedId
      for gname in r.puGroups:
        let gid = if gname == "root": 0
                  elif isNumericId(gname): parseInt(gname)
                  else: gids.getOrDefault(gname, UnknownId)
        members.mgetOrPut(r.puName, @[]).add(gid)
    else: discard
  result.uidOf = proc (name: string): int = uids.getOrDefault(name, UnknownId)
  result.primaryGidOf = proc (name: string): int =
    pgids.getOrDefault(name, UnknownId)
  result.gidOf = proc (name: string): int = gids.getOrDefault(name, UnknownId)
  result.groupsOf = proc (name: string): seq[int] =
    members.getOrDefault(name, @[])
  result.userOfUid = proc (uid: int): string = names.getOrDefault(uid, "")

proc libcUid(name: string; gid: var int): int =
  ## The live host's NSS (glibc's ``getpwnam`` consults every source
  ## nsswitch.conf names; a static musl build reads the files only, which
  ## ``nssCovered`` accounts for).
  let pw = posix.getpwnam(name.cstring)
  if pw == nil: return UnknownId
  gid = int(pw.pw_gid)
  int(pw.pw_uid)

when defined(macosx):
  # Darwin declares the BSD signature in <unistd.h>:
  #   int getgrouplist(const char *name, int basegid, int *groups,
  #                    int *ngroups);
  # (ids as `int`, not `gid_t`), and <grp.h> does not declare it at all.
  type GroupListId = cint
  proc c_getgrouplist(user: cstring; group: GroupListId;
                      groups: ptr GroupListId; ngroups: ptr cint): cint
    {.importc: "getgrouplist", header: "<unistd.h>".}
else:
  # glibc and musl: <grp.h>,
  #   int getgrouplist(const char *user, gid_t group, gid_t *groups,
  #                    int *ngroups);
  type GroupListId = Gid
  proc c_getgrouplist(user: cstring; group: GroupListId;
                      groups: ptr GroupListId; ngroups: ptr cint): cint
    {.importc: "getgrouplist", header: "<grp.h>".}

const MaxGroupListLength = 65536

proc libcGroups(name: string): seq[int] =
  ## Every group NSS gives ``name`` (``getgrouplist(3)``), its primary group
  ## included.
  ##
  ## A list longer than the buffer returns -1. glibc then sets ``ngroups`` to
  ## the length needed; the BSDs and Darwin leave it at what fit. So the
  ## buffer grows to at least twice its size each time rather than trusting
  ## ``ngroups`` alone, up to a bound.
  var g = -1
  if libcUid(name, g) == UnknownId: return
  var size = 64
  while true:
    var buf = newSeq[GroupListId](size)
    var n = cint(size)
    if c_getgrouplist(name.cstring, GroupListId(g), addr buf[0], addr n) >= 0:
      for i in 0 ..< int(n): result.add(int(buf[i]))
      return
    if size >= MaxGroupListLength:
      return @[UnknownId]
    size = min(MaxGroupListLength, max(int(n), size * 2))

proc libcGid(name: string): int =
  let gr = posix.getgrnam(name.cstring)
  if gr == nil: UnknownId else: int(gr.gr_gid)

proc hostAccountLookup*(root = "/"; p: SystemProfile = SystemProfile()): AccountLookup =
  ## The accounts of ``<root>/etc/passwd`` and ``<root>/etc/group``, the
  ## userdb records nss-systemd serves (``UserdbDirs``), on the live root
  ## (``/``) whatever else NSS knows, and the accounts the profile ``p``
  ## creates (``passwd.user``, ``passwd.group``, ``linux.sysusersEntry``):
  ## an account already on the host keeps its ids (neither ``useradd`` nor
  ## ``systemd-sysusers`` changes one), a new one gets its pinned id or
  ## ``AllocatedId``. Memberships a profile adds (``passwd.user``
  ## ``groups``, ``passwd.group`` ``members``) are added to the host's.
  ## ``authoritative`` when the root's nsswitch.conf names only sources
  ## read here (``nssCovered``) and every userdb record could be read.
  var ok = true
  let db = when AccountMutation == "account-nss-unread":
             (users: newSeq[seq[string]](), groups: newSeq[seq[string]]())
           else: userdbRecords(root, ok)
  result = accountLookupOf(readAccountFile(root, "passwd") & db.users,
                           readAccountFile(root, "group") & db.groups, p)
  when AccountMutation == "account-nss-unread":
    result.authoritative = true
  else:
    result.authoritative = ok and nssCovered(root)
    if root == "/" or root.len == 0:
      # The live host: what the files and the profile do not know, NSS may.
      let filesUid = result.uidOf
      let filesPgid = result.primaryGidOf
      let filesGid = result.gidOf
      result.uidOf = proc (name: string): int =
        result = filesUid(name)
        if result == UnknownId:
          var g = -1
          result = libcUid(name, g)
      result.primaryGidOf = proc (name: string): int =
        result = filesPgid(name)
        if result == UnknownId:
          var g = UnknownId
          discard libcUid(name, g)
          result = g
      result.gidOf = proc (name: string): int =
        result = filesGid(name)
        if result == UnknownId: result = libcGid(name)
      let filesGroups = result.groupsOf
      result.groupsOf = proc (name: string): seq[int] =
        # An account only NSS knows: its memberships are NSS's too.
        result = filesGroups(name)
        if filesUid(name) == UnknownId: result.add(libcGroups(name))

proc profileAccountLookup*(p: SystemProfile): AccountLookup =
  ## Only the accounts the profile ``p`` creates, with the ids and
  ## memberships ``hostAccountLookup`` would give them on a host that has
  ## none of its own: no host database is read, so a check made at parse
  ## time with it decides the same on every host. ``root`` still resolves
  ## (``resolveServiceAccount`` knows it by name), and any other account
  ## the profile does not create is ``UnknownId``. ``authoritative``: it
  ## decides as for a host that has no accounts of its own, by design.
  result = accountLookupOf(@[], @[], p)
  result.authoritative = true
