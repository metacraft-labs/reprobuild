## Generation 0: the add-on's own objects.
##
## Bootstrap's last step applies one generation through ``repro infra
## apply``, the same path every later generation takes; bootstrap has no
## apply code of its own. That generation contains only what the add-on
## needs to exist on the host:
##
## - ``repro-addon.target``: the target the add-on's units hang off, wanted
##   by ``multi-user.target``. Nothing of the base ``Requires=`` it, so a
##   broken add-on target cannot hold up the base's boot. The one exception
##   is ``repro-addon-boot-hold.service``, which ``sysinit.target``
##   requires (§13 decision 172): it fails closed (every path its script
##   means exits 0; anything else -- an overrun, a kill, a failed exec --
##   fails it, and sysinit.target with it; decision 172 as amended
##   2026-11-17 and 2026-11-21);
##   what it cannot cover -- a missing or unloadable unit file while the
##   ``sysinit.target.requires`` link remains, a hang setting up its
##   namespace past ``TimeoutStartSec=``, a fork or resource failure -- is
##   the decision's stated residual: uninstall removes the link with the
##   unit, and ``repro system addon verify`` reports a link left dangling
##   or a unit systemd cannot load;
## - ``repro-store.mount``: ``/repro/store`` bind-mounted read-only over
##   itself, so no process on the host can write the store through the
##   ordinary mount namespace (the apply process gets a private writable
##   view; see ``store_root.withWritableStore``);
## - ``repro-addon-reassert.service``: at boot, finishes or reverts an
##   interrupted switch and reports whether every ledger object still
##   matches its digest. It never re-applies on drift, and it has no
##   network;
## - the apt hook ``/etc/apt/apt.conf.d/90repro-addon``: a report-only
##   ``DPkg::Post-Invoke`` that can never fail or stall a dpkg run, even when
##   the binary it names is missing, fails or hangs (``aptHookCommand``).
##   On a Debian-family base only: an Arch-family base carries nothing
##   under ``/etc/apt`` (``PackageManagerHook``);
## - on an Arch-family base, the ALPM hook
##   ``/etc/pacman.d/hooks/90-repro-addon.hook`` instead: the same bounded,
##   report-only command after every pacman transaction (``alpmHook``,
##   spec §7.8; milestone AR6);
## - on an Omarchy base, the post-update hook in the ``omarchyAccount``'s
##   home (``omarchyHookScript``, spec §4.3.2). It is not part of the own
##   profile: a file in a directory the account owns is written and
##   removed only by ``omarchy_hook.nim`` (the no-follow writer with the
##   owner checks), never by the infra drivers, and is ledgered as its own
##   class (``lcOmarchyHook``);
## - ``/etc/profile.d/repro-addon.sh``: the add-on's ``repro`` on ``PATH``
##   (appended). The profile DSL's ``addOnToolPath()`` writes a file of its
##   own, ``/etc/profile.d/repro-addon-tools.sh`` (``repro_profile``
##   ``AddOnToolPathFile``): one file, one writer -- spec §4.1;
## - the trust anchors under ``/etc/repro/anchors``.
##
## Every path here must be absent before bootstrap (the preflight checks
## it), which is what makes "bootstrap changes nothing pre-existing" a
## property of this list rather than a hope. The pre-bootstrap inputs the
## preflight takes over (spec §6.1) are never on this list.
##
## The text this module renders is the canonical system-profile text
## ``repro infra apply`` parses (``repro_infra/profile.parseSystemProfile``).
## That format has no escapes, so file bodies are not written inline: each
## is a content-addressed file in the add-on's own store prefix, named by
## its SHA-256 and referenced with ``sourceLocal``. Unit bodies are inline,
## and ``assertInlineSafe`` refuses any character the format cannot carry
## rather than letting the parser misread it.

import std/[algorithm, strutils]

import repro_elevation/posix_system_parse
from repro_infra/profile import SecretsBootUnit
from repro_infra/apply import EssentialUnits

from ./effective_floor import StartHoldText, MinimalStartHoldText, StartHoldAssertion
import ./fingerprint
import ./mutations

type
  OwnObjectKind* = enum
    ookUnit, ookEtcFile

  OwnObject* = object
    kind*: OwnObjectKind
    path*: string        ## absolute target path
    unit*: string        ## unit name (ookUnit)
    content*: string
    enabled*: bool       ## ookUnit: ``systemctl enable --now``

  PackageManagerHook* = enum
    ## Which package manager's report-only hook generation 0 carries: the
    ## hook is per base (spec §6.2 step 4, §7.8; §13 decision on Arch's
    ## generation 0). The zero value is apt, so every Debian-family caller
    ## keeps the generation 0 it had.
    pmhApt = "apt"
      ## ``/etc/apt/apt.conf.d/90repro-addon`` (Debian, Ubuntu, Raspberry
      ## Pi OS).
    pmhNone = "none"
      ## No package-manager hook. No caller renders it since AR6 (an
      ## Arch-family base carries the ALPM hook); kept so a test can render
      ## a generation 0 with neither hook.
    pmhAlpm = "alpm"
      ## ``/etc/pacman.d/hooks/90-repro-addon.hook`` (Arch, Omarchy; spec
      ## §7.8, §13 decision 130). Nothing is written under ``/etc/apt``.

  Gen0Inputs* = object
    reproExe*: string           ## the add-on's ``repro`` inside the store
    packageManagerHook*: PackageManagerHook
      ## The base's package-manager hook (``pmhApt`` unless the preflight
      ## found an Arch-family base).
    deploySigners*: seq[string] ## deploy-manifest signer keys (hex), canonical
    cacheUrl*: string           ## the binary cache to substitute from, or ""
    cachePublishers*: seq[string] ## the only producer keys trusted for it
    agent*: AgentUnitsInputs    ## the deploy agent's units (A8); none when
                                ## ``agent.target`` is empty
    egress*: EgressObserverInputs
      ## The egress observer; none when ``egress.nft`` is empty.
    evidence*: EvidenceUnitsInputs
      ## The Evidence sink and the units that ship to it (A11, spec §10.4);
      ## none when ``evidence.sinkAddress`` is empty, so a host bootstrapped
      ## without a sink keeps the generation 0 it had.
    reproSubvolume*: ReproSubvolumeMount
      ## On a btrfs root, where ``/repro``'s subvolume is (spec §5.1):
      ## ``repro.mount`` mounts it by that path, so a root snapshot booted
      ## from the boot menu still finds the store. Empty otherwise.
    omarchyHome*: string
      ## On an Omarchy base, the ``omarchyAccount``'s home (from the
      ## password database): generation 0 then carries the post-update
      ## hook there (``omarchy_hook.nim``), and the re-assert unit sees
      ## ``/home`` read-only so it can compare the hook with the ledger
      ## (``reassertUnit``). "" on every other base.

  ReproSubvolumeMount* = object
    ## The ``/repro`` subvolume as a mount names it from any root: the
    ## filesystem's device by UUID and the subvolume's path from the
    ## filesystem's top (``/@/repro`` under Omarchy's ``@``, ``/repro``
    ## when ``/`` is the top-level subvolume). btrfs(5) ``subvol=``.
    what*: string    ## ``/dev/disk/by-uuid/<uuid>``
    subvol*: string  ## the path for ``subvol=``

  EgressObserverInputs* = object
    ## The deploy agent's egress observer (owner decision 2026-11-04, threat
    ## model G40, DET-AO-3): the add-on's own nftables table, counting and
    ## logging every packet from the fetch unit's slice to an address the
    ## unit may not reach. Present on a host with both the deploy agent and
    ## an Evidence sink; bootstrap refuses one whose base cannot carry it.
    nft*: string                     ## the base's ``nft`` ("" = none)
    allowedAddresses*: seq[string]   ## the fetch unit's, as its allow-list

  EvidenceUnitsInputs* = object
    ## Where this host's evidence records go (spec §10.4): one Evidence sink
    ## (reprobuild's ``repro-evidence-sink``), named by address -- the
    ## shipping unit has no DNS -- and pinned by its own CA certificate, the
    ## only certificate the shipping unit trusts for it.
    sinkAddress*: string        ## an IPv4 or IPv6 literal
    sinkPort*: int
    sinkCaPem*: string          ## the sink's host CA (PEM)
    sinkHostId*: string         ## its host id (64 hex), derived from the CA
    heartbeatSec*: int          ## the shipping unit's timer (0: the default)

  AgentUnitsInputs* = object
    ## What generation 0 needs to carry the deploy agent's two units (spec
    ## §9.1): the target, the manifest sources, the addresses the fetch
    ## unit may reach, and the names it resolves through its own hosts
    ## file (it has no DNS).
    target*: string
    sources*: seq[string]
    allowedAddresses*: seq[string]   ## sorted, for ``IPAddressAllow=``
    hosts*: seq[tuple[address, name: string]]  ## sorted
    profileCompiler*: string         ## "" when none is configured
    pollIntervalSec*: int
      ## The fetch timer's ``OnUnitActiveSec=`` in seconds; 0 is the default
      ## (``DefaultAgentPollSec``). A tick's evidence record carries it, so
      ## the off-host silence check knows when a tick is overdue (DET-AO-8).

const
  SystemdUnitDir* = "/etc/systemd/system"
  AddonTarget* = "repro-addon.target"
  StoreMountUnit* = "repro-store.mount"
  ReassertUnit* = "repro-addon-reassert.service"
  BootHoldUnit* = "repro-addon-boot-hold.service"
  BootConfirmUnit* = "repro-addon-boot-confirm.service"
    ## Replays, after the boot re-assertion, a pending switch whose
    ## generation has a health-checked floored unit, so its confirm sees
    ## the unit start (``bootConfirmUnit``; §13 decision 157).
    ## Puts a pending switch's start holds back early in boot, before
    ## ``sysinit.target`` and so before any socket, path or timer unit can
    ## start (``bootHoldUnit``; §13 decision 159).
  BootHoldTimeoutSec* = 60
    ## The boot-hold unit's start timeout: it is on the base's boot path,
    ## and it writes a few files and reloads systemd once.
  BootOnlyUnits* = [BootHoldUnit, BootConfirmUnit]
    ## The add-on's units that run only at boot and are never started at run
    ## time (§10.1, §13 decision 196): the boot-hold unit, which
    ## ``sysinit.target`` requires and which re-arms a pending switch's holds
    ## before any trigger starts, and the boot-confirm unit, a boot run of the
    ## replay with the boot's confirm cap. Both are conditioned on the pending
    ## marker, which every switch and recovery writes before it starts
    ## anything, and are inactive once they have run, so neither a switch
    ## (``transitions.planTransitions``, the ``bootOnly`` fact) nor a recovery
    ## (``reassert.committedStarts``) may read "enabled and not active" as
    ## "start it": the start would run the boot-time script at run time.
  PendingMarkerPath* = "/var/lib/repro/system/addon/pending"
    ## The pending-switch marker (``static_tree.pendingMarkerPath`` of the
    ## system state directory), the boot-hold unit's condition.
  BootHoldRecordPath* = "/var/lib/repro/system/addon/boot-holds"
    ## The pending switch's start holds, one drop-in directory name per line
    ## (``static_tree.bootHoldRecordPath``).
  BootHoldTextPath* = "/var/lib/repro/system/addon/boot-hold.conf"
    ## The start hold's text, beside the record, for the shell to copy
    ## (``static_tree.bootHoldTextPath``).
  BootHoldsWrittenList* = "/run/repro-addon/boot-holds-written"
    ## The holds the boot-hold unit wrote, one path per line, for the
    ## re-assertion to lift once the switch is resolved.
  RuntimeUnitDirPath* = "/run/systemd/system"
  StartHoldFileName* = "zz-repro-addon-floor-hold.conf"
    ## ``effective_floor.StartHoldName``, spelled here for the unit text.
  ReassertTimeoutMin* = 90
    ## The re-assert unit's start timeout: a recovery killed at it leaves
    ## its marker for the next boot.
  BootConfirmCapSec* = 30 * 60
    ## At boot a recovery may run two confirms -- the replay's and, when it
    ## fails, its revert's -- each capped at this, whatever the profile's
    ## ``confirmTimeout``, so both fit inside ``ReassertTimeoutMin`` with
    ## half an hour left for the transitions themselves.
  SecretsUnit* = SecretsBootUnit
    ## ``repro-addon-secrets.service`` (``secretsUnit``).
  SecretsUnitTimeoutSec* = 60
    ## The secrets unit's start timeout: it is on the base's boot path.
  ReassertReportPath* = "/var/lib/repro/system/addon/reassert-report"
    ## Where the re-assert unit's last report is kept (``reassert.nim``).
  AptHookPath* = "/etc/apt/apt.conf.d/90repro-addon"
  ProfileDPath* = "/etc/profile.d/repro-addon.sh"
  AnchorsDir* = "/etc/repro/anchors"
  DeploySignersPath* = AnchorsDir & "/deploy-signers.anchors"
  CachesConfPath* = "/etc/repro/caches.conf"
  SupersedableOwnPaths* = [DeploySignersPath, CachesConfPath]
    ## The generation-0 objects a profile may take over (spec §9,
    ## "Generation-0 objects a profile supersedes"): the two configuration
    ## files bootstrap only seeds -- whom manifests may be signed by, and
    ## which cache with which publisher keys. A profile that declares one
    ## becomes its single writer; generation 0's copy comes back when the
    ## profile stops declaring it (a rollback to generation 0 among them).
    ## Every other object of generation 0 is the add-on's runtime (its
    ## units, the apt hook, /etc/profile.d) or the deploy agent's
    ## confinement (agent.conf, the fetch unit's pinned hosts): a profile,
    ## and so a deploy manifest, that could replace those could switch off
    ## the add-on's recovery or widen the agent's sandbox, so they stay
    ## refused.
    ## The system binary-cache client configuration (``repro_binary_cache_client
    ## /caches_config``): the cache list every substitution on the host reads,
    ## each cache with the only producer keys trusted for it.
  StoreRoot* = "/repro/store"
  # --- Milestone A11: evidence (spec §10.4, §10.5). ----------------------
  EvidenceConfPath* = "/etc/repro/evidence.conf"
    ## The Evidence sink this host ships to and the intervals the off-host
    ## silence check expects records at (``renderEvidenceConf``).
  EvidenceSinkCaPath* = "/etc/repro/evidence-sink.crt"
    ## The sink's host CA: the one certificate the shipping unit trusts for
    ## the sink (never the peer-cache anchors, threat model G28's rule).
  EvidenceStateDir* = "/var/lib/repro/evidence"
    ## ``0700 root``: the host's sink write credential (``host-ca.key``,
    ## ``host-ca.crt``) and the apt hook harvest's cursor. The shipping unit
    ## runs as a dynamic user (§13 decision 181) and cannot open it: systemd
    ## hands it the credential through ``LoadCredential=``.
  EvidenceCredentialCertPath* = EvidenceStateDir & "/host-ca.crt"
  EvidenceCredentialKeyPath* = EvidenceStateDir & "/host-ca.key"
  AttestationKeyPath* = "/var/lib/repro/agent/attestation.key"
    ## The host's generation-attestation key (``0400 root``, beside the
    ## recipient key), generated at bootstrap; its public half is in the
    ## first evidence record. Readable by the root units that write records
    ## (apply, re-assert, apt hook), never by the shipping unit.
  AttestationPubPath* = "/var/lib/repro/agent/attestation.pub"
  EvidenceDirPath* = "/var/lib/repro/system/addon/evidence"
    ## The local records (one JSON document per event, spec §10.4).
  EvidenceSeqDirPath* = "/var/lib/repro/system/addon/evidence-seq"
    ## The host's evidence sequence (spec §10.4 "The host's evidence
    ## sequence", threat model G57): root's ``0700`` directory holding the
    ## counter (``last``, the last number assigned) and the lock every root
    ## writer of a record takes while it numbers one (``evidence_seq``).
    ## Beside the local records, not inside them: the egress check writes
    ## ``EvidenceDirPath`` and nothing else (``egressCheckUnit``), so it
    ## cannot rewind the counter, and the shipping unit's dynamic user has
    ## ``/var/lib/repro`` hidden. Every other root writer runs with ``/var``
    ## writable (``PrivilegedWritablePaths``) or unconfined.
  EvidenceShipUser* = "repro-addon-evidence"
    ## The shipping unit's dynamic user (``DynamicUser=``, §13 decision
    ## 181): no account in ``/etc/passwd``, so bootstrap adds none (T23).
    ## The transient runs that ship for ``contain``, ``release``, uninstall
    ## and ``evidence-credential-check`` name the same user, so they share
    ## its state directory, its outbox and ``ship.lock``.
  EvidenceShipStateDir* =
    when mutated("evidence-ship-runs-as-root"): "/var/lib/repro-addon-evidence"
    else: "/var/lib/private/repro-addon-evidence"
    ## The dynamic user's ``StateDirectory=`` as root sees it (systemd links
    ## ``/var/lib/repro-addon-evidence`` to it): the outbox, the shipping
    ## cursor, the sink's last receipt and ``ship.lock``.
  EvidenceShipStatePaths* = ["/var/lib/private/repro-addon-evidence",
                             "/var/lib/repro-addon-evidence"]
    ## What uninstall removes of that state directory.
  EvidenceShipUnitStateDir* = "/var/lib/repro-addon-evidence"
    ## The same directory as the shipping unit sees it.
  EvidenceOutboxPath* = EvidenceShipStateDir & "/outbox"
    ## Each record as the sink receives it, until the sink acknowledges it.
    ## Owned by the shipping unit's dynamic user; the root writers write
    ## each entry through descriptors that follow no link and hand it to
    ## that user (``record_dir.writeDelegatedEntry``). A root reader takes
    ## only entry names from it, never their bytes (§13 decision 181).
  LegacyOutboxPath* = EvidenceDirPath & "/outbox"
    ## Where the outbox was before §13 decision 181: root's, under the
    ## evidence directory. A host an engine before it bootstrapped still has
    ## its queued records there, and an engine unit not yet re-pointed may
    ## still write there; the privileged harvest moves them into the dynamic
    ## user's outbox (``evidence_ship.moveLegacyShipState``, the owner's
    ## decision of 2026-11-26).
  LegacyShipStateNames* = ["receipt", "last-ship", "last-heartbeat",
                           "ship-failures", "ship-broken"]
    ## The shipping state that was in ``EvidenceStateDir`` before decision
    ## 181 and is in the dynamic user's state directory since: the sink's
    ## last receipt, the shipping and heartbeat times, the backoff count and
    ## the last broken-credential report. The hook log harvest's cursors
    ## (``apt-hook.cursor``, ``alpm-hook.cursor``) and the sink credential
    ## stay in ``EvidenceStateDir``, where root keeps reading them.
  EgressDropDir* = EvidenceDirPath & "/egress-drop"
    ## The egress check's sink-form entries (§13 decision 188): a root-owned
    ## directory inside the root-only evidence directory, which the check
    ## writes without ``CAP_DAC_OVERRIDE``. The shipping unit's privileged
    ## first step (``ExecStartPre=+ ... evidence-harvest``) moves each entry
    ## into the outbox: not through a link, regular files only, each under
    ## ``DropEntryMaxBytes``.
  DropEntryMaxBytes* = 256 * 1024
    ## The largest drop entry the harvest moves; a larger one is removed and
    ## reported (an egress check record is a few hundred bytes).
  EvidenceShipConfinedEnv* = "REPRO_ADDON_SHIP_CONFINED"
    ## Set in the shipping unit and its transient runs: the shipping and
    ## credential-check commands decode the sink's bytes only where it is
    ## set, and hand themselves to a confined run otherwise.
  EvidenceCredentialNames* = ["host-ca.crt", "host-ca.key"]
    ## The credential's names under ``$CREDENTIALS_DIRECTORY``.
  StoreQuarantinePath* = "/var/lib/repro/system/addon/store-quarantine"
    ## Store paths whose bytes differed from their realisation digest (spec
    ## §13 decision 46): one per line; no switch uses one again.
  StoreAdoptedDigestsPath* = "/var/lib/repro/system/addon/store-digests"
    ## Digests an operator recorded for prefixes realised before receipts
    ## carried one (``store-verify --adopt-unverified``): ``<path> <digest>``.
  StoreVerifyUnit* = "repro-addon-store-verify.service"
  StoreVerifyTimer* = "repro-addon-store-verify.timer"
  StoreVerifyIntervalSec* = 6 * 3600
  StoreVerifyBudgetSec* = 900
    ## One verification run's time budget; what it does not reach is the
    ## next run's first work (a rotating cursor).
  EvidenceShipUnit* = "repro-addon-evidence.service"
  EvidenceShipPathUnit* = "repro-addon-evidence.path"
  ShipBackoffMaxSec* = 240
    ## The longest a shipping run waits before it exits (the backoff's
    ## ceiling).
  ShipLockWaitSec* = 120
    ## The longest a shipping run waits for another one to finish.
  ShipDrainTimeoutSec* = 20
    ## The longest one pass of a shipping run waits for the sink.
  ShipPassesMaxN* = 20
    ## Re-listings of the outbox one run makes (``ShipPassesMax``).
  EvidenceShipTimeoutStartSec* = 900
    ## ``TimeoutStartSec=`` of the shipping unit (a oneshot: it covers the
    ## whole run, the backoff's wait included). Strictly above the longest
    ## run its own bounds allow, so systemd never kills a run that is
    ## waiting by design (A11 review round 2: the 300 s ceiling equalled
    ## the 5 min timeout, and every run past five minutes of an
    ## unreachable sink ended killed).

  EvidenceShipTimer* = "repro-addon-evidence.timer"
  AgentSlice* = "system-reproagent.slice"
    ## The fetch unit's slice when the egress observer is present: a slice
    ## of its own, active for as long as the observer is, so the table's
    ## ``socket cgroupv2`` match (resolved when the rule is loaded) names a
    ## cgroup that exists. Under ``system.slice``, so it adds no parent.
  AgentSliceCgroup* = "system.slice/" & AgentSlice
  EgressNftPath* = "/etc/repro/egress.nft"
  EgressUnit* = "repro-addon-egress.service"
  EgressCheckUnit* = "repro-addon-egress-check.service"
  EgressCheckTimer* = "repro-addon-egress-check.timer"
  HostNftablesUnit* = "nftables.service"
    ## The distribution's ruleset loader, whose flush deletes the egress
    ## observer's table; the observer unit is tied to it by reference.
  DefaultEvidenceHeartbeatSec* = 300
  DefaultAgentPollSec* = 300
  AgentPollRandomDelaySec* = 30
  AgentConfPath* = "/etc/repro/agent.conf"
    ## The deploy agent's configuration on an add-on host (A8): ``target``,
    ## one ``source`` line per manifest source, ``profile-compiler``.
  AgentHostsPath* = "/etc/repro/agent-hosts"
    ## The fetch unit's ``/etc/hosts``: the origins named by host name,
    ## with the addresses they had when generation 0 was rendered.
  AgentFetchUnit* = "repro-agent-fetch.service"
  AgentFetchTimer* = "repro-agent-fetch.timer"
  AgentApplyUnit* = "repro-agent-apply.service"
  AgentFetchStateName* = "repro-agent-fetch"
  AgentFetchStatePaths* = ["/var/lib/private/repro-agent-fetch",
                           "/var/lib/repro-agent-fetch"]
    ## Where systemd keeps that dynamic user's StateDirectory=; uninstall
    ## removes both.
  AgentCompileDirName* = "compile"
    ## The profile compile's directory under the fetch unit's state
    ## directory (its caches persist between ticks).
    ## The fetch unit's ``StateDirectory=``: ``/var/lib/repro-agent-fetch``
    ## (``/var/lib/private/...`` under ``DynamicUser=``), the staging area.
  AgentApplyCapabilities* = ["CAP_CHOWN", "CAP_DAC_OVERRIDE",
    "CAP_DAC_READ_SEARCH", "CAP_FOWNER", "CAP_FSETID", "CAP_KILL",
    "CAP_SETGID", "CAP_SETUID", "CAP_SETPCAP", "CAP_SYS_ADMIN",
    "CAP_SYS_PTRACE", "CAP_MKNOD", "CAP_IPC_LOCK", "CAP_AUDIT_WRITE",
    "CAP_LINUX_IMMUTABLE"]
    ## The apply unit's bounding set: what the switch's typed operations
    ## need (file ownership and modes across /etc and the store, account
    ## creation, mlock of plaintext secrets) and NOT ``CAP_NET_ADMIN``:
    ## every class that would need it -- firewall, network, sshd drop-ins --
    ## is refused in agent applies (spec §9.1).
    ##
    ## Two are broad and each is needed for one thing (A8 review, low):
    ##
    ## - ``CAP_SYS_ADMIN``: the store's private writable view
    ##   (``repro_elevation/store_view``) is ``unshare(CLONE_NEWNS)`` and a
    ##   bind remount of ``/repro/store``, both of which require it
    ##   (unshare(2), mount(2)). ``AgentApplyConfinement`` then restricts
    ##   namespaces to mount namespaces, so it cannot enter or create any
    ##   other.
    ## - ``CAP_SYS_PTRACE``: the secrets directory is reached through
    ##   ``/proc/1/root`` (PID 1's mount namespace, since this unit has its
    ##   own), and following another process's ``/proc/<pid>/root`` takes a
    ##   ptrace-mode access check that a process with fewer capabilities
    ##   than PID 1 passes only with it (proc(5), ptrace(2) "Ptrace access
    ##   mode checking"). The ``@debug`` system calls (``ptrace``,
    ##   ``process_vm_readv``/``writev``) are filtered out, so it is no
    ##   more than that check.
  PrivilegedWritablePaths* = "/etc /var /run -/usr/local/etc -" &
    "/repro/store"
    ## ``ReadWritePaths=`` of the add-on's root units under
    ## ``ProtectSystem=strict`` (spec §9.1, §10.1): what an apply writes --
    ## ``/etc`` (managed files, units, accounts, fragments) and
    ## ``/usr/local/etc`` (the other managed root, spec §4.4; ``-``
    ## because a base need not have it), ``/var`` (its
    ## state, the ``.deb`` cache, tmpfiles targets), ``/run`` (the pending
    ## marker's lock, the secrets tmpfs) -- and the store, which stays a
    ## read-only bind there too: a writer enters its private writable view
    ## (``store_view``). ``-`` because the re-assert unit must still run,
    ## and report ``degraded``, when the store is gone. ``/usr``, ``/boot``,
    ## ``/opt``, ``/srv`` and the rest of the base are read-only to them;
    ## ``ProtectHome=yes`` hides ``/home`` and ``/root``.

  PrivilegedSyscallFilter* =
    when mutated("privileged-filter-without-mount-chown"):
      # Falsifying build of the syscall-trace gate: the traced additions
      # left out, so the store view's mount and tmpfiles' fchown are denied.
      "SystemCallFilter=@system-service\n" &
      "SystemCallFilter=~@privileged @resources @obsolete @clock " &
      "@cpu-emulation @debug @module @raw-io @reboot @swap\n" &
      "SystemCallFilter=capset\n"
    else:
      "SystemCallFilter=@system-service @mount\n" &
      "SystemCallFilter=~@privileged @resources @obsolete @clock " &
      "@cpu-emulation @debug @module @raw-io @reboot @swap\n" &
      "SystemCallFilter=@chown capset\n"
    ## The root units' syscall filter (CONF-3): the deployment policy's
    ## recipe (``@system-service``, then ``~@privileged ~@resources
    ## ~@obsolete``) with what the trace of the units shows they use and
    ## the recipe takes away: ``@mount`` (the store's private writable
    ## view; ``unshare`` is in ``@process``, the bind remount is
    ## ``mount``), and ``@chown`` and ``capset`` from ``@privileged``
    ## (tmpfiles and account ownership, and the tools the apply runs
    ## setting their capabilities). systemd reads the lines in order: the
    ## first is the allow-list, a ``~`` line removes, a later plain line
    ## adds back (systemd.exec(5)). Derived with
    ## ``t_e2e_addon_unit_syscall_filters_cover_their_traces`` under
    ## ``REPRO_ADDON_SYSCALL_BASELINE=1``, which logs every call outside the
    ## recipe: on Debian 13 the apply unit made ``capset``, ``fchown`` and
    ## ``mount``, the re-assert, secrets and fetch units none. The groups
    ## are named rather than the calls, so the 32-bit spellings
    ## (``fchown32``) an armhf host makes are covered too.

  FetchSyscallFilter* = "SystemCallFilter=@system-service\n" &
    "SystemCallFilter=~@privileged @resources @obsolete\n"
    ## The fetch unit's filter (CONF-3): the policy recipe as it stands.
    ## Its trace (the fetch, the substitution and a profile compile with
    ## the host's C compiler) uses nothing it takes away; see
    ## ``PrivilegedSyscallFilter`` for how it is derived.

const EgressUnitsFloor* =
  when mutated("egress-units-unhardened"): ""
  else:
    "MemoryDenyWriteExecute=yes\n" & FetchSyscallFilter &
    "SystemCallErrorNumber=EPERM\n"
  ## The CONF-1 settings the egress observer and its check had left unset
  ## with no reason given (A11 round 28): ``nft`` and the add-on binary
  ## need no writable-and-executable memory, and both run within the fetch
  ## unit's filter, the policy recipe (``@system-service`` without
  ## ``@privileged @resources @obsolete``). The filter is derived as CONF-3
  ## derives the others (``PrivilegedSyscallFilter``):
  ## ``t_e2e_addon_unit_syscall_filters_cover_their_traces`` drives both
  ## units -- the table loaded, reloaded and deleted, the check reading its
  ## counters after every fetch -- and under
  ## ``REPRO_ADDON_SYSCALL_BASELINE=1`` neither made a call outside the
  ## recipe (Debian 13); by default it runs them under this filter with
  ## kill and finds no kill.

proc privilegedConfinement*(network: bool; homeReadOnly = false): string =
  ## The CONF-1 floor of the add-on's root units -- the apply unit, and the
  ## re-assert and secrets units, which run "the apply unit's confinement"
  ## (spec §7.7, §9.1). Root, but a bounded capability set
  ## (``AgentApplyCapabilities``), a read-only base outside
  ## ``PrivilegedWritablePaths``, private ``/tmp`` and devices, the kernel,
  ## clock and host-name protections, mount namespaces only, no realtime,
  ## no setuid creation, no write-and-execute memory, a native-only syscall
  ## filter whose denials fail the call (``EPERM``) instead of killing a
  ## switch half-way, and -- unless ``network`` -- no network at all.
  ##
  ## Not set, and why: ``UMask=0077`` (the apply creates directories under
  ## ``/etc`` and ``/var`` that the services it runs must read; their
  ## modes come from the umask); ``ProcSubset=pid`` (the units read
  ## ``/proc/1/root`` and mount tables only, but the tools they run --
  ## ``useradd``, ``systemd-tmpfiles`` -- read ``/proc`` beyond PIDs).
  ## systemd ignores a key starting ``X-`` (systemd.syntax(7)), so the
  ## reasons are carried in the unit itself (CONF-1: "document per setting,
  ## in the unit, why it cannot").
  let caps = when mutated("agent-apply-has-cap-net-admin"):
               AgentApplyCapabilities.join(" ") & " CAP_NET_ADMIN"
             else: AgentApplyCapabilities.join(" ")
  let protectSystem = when mutated("apply-unit-without-protect-system"): ""
                      else: "ProtectSystem=strict\n" &
                            "ReadWritePaths=" & PrivilegedWritablePaths & "\n"
  result = "NoNewPrivileges=yes\n" &
    "CapabilityBoundingSet=" & caps & "\n" &
    protectSystem &
    # ``homeReadOnly``: the re-assert unit of an Omarchy base, which
    # compares the post-update hook in the account's home with the ledger
    # (spec §4.3.2, §7.7). It still cannot write there.
    (if homeReadOnly: "ProtectHome=read-only\n" else: "ProtectHome=yes\n") &
    "PrivateTmp=yes\n" &
    "PrivateDevices=yes\n" &
    "ProtectKernelTunables=yes\n" &
    "ProtectKernelModules=yes\n" &
    "ProtectKernelLogs=yes\n" &
    "ProtectControlGroups=yes\n" &
    "ProtectClock=yes\n" &
    "ProtectHostname=yes\n" &
    "ProtectProc=invisible\n" &
    "RestrictNamespaces=mnt\n" &
    "RestrictRealtime=yes\n" &
    "RestrictSUIDSGID=yes\n" &
    "LockPersonality=yes\n" &
    "MemoryDenyWriteExecute=yes\n" &
    "SystemCallArchitectures=native\n" &
    PrivilegedSyscallFilter &
    "SystemCallErrorNumber=EPERM\n" &
    "X-Repro-Floor-Unset=UMask: the directories it creates for services " &
      "take their modes from it; ProcSubset: the tools it runs read /proc " &
      "beyond PIDs\n"
  if not network:
    result.add("PrivateNetwork=yes\nIPAddressDeny=any\n" &
               "RestrictAddressFamilies=AF_UNIX AF_NETLINK\n")

proc unitPath*(name: string): string =
  ## The unit file the driver writes for ``name``: the driver's own
  ## derivation (``systemUnitPath``), so what the collision pass observes
  ## and what the write lands on are one string by construction.
  systemUnitPath(name)

static:
  doAssert ShipBackoffMaxSec + ShipLockWaitSec +
           ShipPassesMaxN * ShipDrainTimeoutSec < EvidenceShipTimeoutStartSec,
    "the shipping unit's timeout must exceed its longest run"

proc assertInlineSafe*(what, text: string) =
  ## The canonical profile text has no escapes: a double quote ends the
  ## value, ``#`` on a continuation line starts a comment, and a brace can
  ## end the stanza. A unit body containing one would be silently misread,
  ## so it is refused here instead.
  for c in text:
    if c in {'"', '#', '{', '}', '\\'}:
      raise newException(ValueError, what & " contains '" & c &
        "', which the canonical system-profile text cannot carry inline")

proc targetUnit(): string =
  # Wanted by multi-user.target so the add-on's units come up at boot, but
  # NOT ordered before it: a target complements every unit it wants with
  # `After=` unless that unit sets `DefaultDependencies=no` (systemd.target(5),
  # "Default Dependencies"). With the default, multi-user.target would wait
  # for this target, which waits for the re-assert unit -- the add-on's
  # recovery would hold up the base's boot. The shutdown ordering the
  # default would have added is stated explicitly.
  when mutated("addon-target-in-boot-order"):
    # The falsifying mutation: the default dependencies, which put this
    # target -- and the recovery ordered before it -- in multi-user's way.
    """[Unit]
Description=Reprobuild add-on services
Documentation=man:systemd.special(7)

[Install]
WantedBy=multi-user.target
"""
  else:
    """[Unit]
Description=Reprobuild add-on services
Documentation=man:systemd.special(7)
DefaultDependencies=no
Conflicts=shutdown.target
Before=shutdown.target

[Install]
WantedBy=multi-user.target
"""

const ReproMountUnit* = "repro.mount"
  ## ``/repro`` mounted from its own subvolume (btrfs roots only).

proc reproMountUnit*(m: ReproSubvolumeMount): string =
  ## ``/repro``'s subvolume mounted at ``/repro`` by its path from the
  ## filesystem's top (spec §5.1, AR4). In the running root the subvolume
  ## is already there, nested, and the mount puts it over itself; in a
  ## snapshot of the root booted from the boot menu, ``/repro`` is the
  ## empty directory btrfs leaves where a nested subvolume was (a snapshot
  ## never descends into one), and this mount is what brings the store
  ## back, not rolled back. ``repro-store.mount``'s ``RequiresMountsFor=
  ## /repro`` orders the store's read-only bind after it.
  "[Unit]\nDescription=Reprobuild add-on root (its own btrfs subvolume)\n" &
    "Before=repro-addon.target\n\n[Mount]\nWhat=" & m.what &
    "\nWhere=/repro\nType=btrfs\nOptions=subvol=" & m.subvol &
    "\n\n[Install]\nWantedBy=repro-addon.target\n"

proc storeMountUnit(): string =
  # A bind mount of the store over itself, read-only. ``DefaultDependencies``
  # stays on: this is not needed early, and leaving it on keeps the mount out
  # of the base's local-fs.target.
  when mutated("store-mount-writable"):
    # The falsifying mutation (e2e_addon_store_is_read_only_to_everything_else):
    # the bind without `ro`, so every root process can write the store.
    return """[Unit]
Description=Reprobuild add-on store, read-only
RequiresMountsFor=/repro
Before=repro-addon.target

[Mount]
What=/repro/store
Where=/repro/store
Type=none
Options=bind

[Install]
WantedBy=repro-addon.target
"""
  """[Unit]
Description=Reprobuild add-on store, read-only
RequiresMountsFor=/repro
Before=repro-addon.target

[Mount]
What=/repro/store
Where=/repro/store
Type=none
Options=bind,ro

[Install]
WantedBy=repro-addon.target
"""

const NoSwapLine* =
  # Both boot units open sealed envelopes. The plaintext is locked in RAM
  # (``locked_buffer``), which LimitMEMLOCK=infinity lets them do whatever
  # the size; where a cgroup v2 memory controller exists their control
  # group also may not swap, as defence in depth (spec §10.3).
  when mutated("secrets-plaintext-swappable"): "LimitMEMLOCK=infinity\n"
  else: "MemorySwapMax=0\nLimitMEMLOCK=infinity\n"

proc reassertUnit*(reproExe: string; homeReadOnly = false): string =
  # Boot-time re-assertion (§7.7): finishes or reverts an interrupted
  # switch, checks the current generation and reports ok / drift /
  # degraded. It never re-applies on drift.
  #
  # It must not be able to hold up the base's boot: it is wanted only by
  # the add-on's target, never by multi-user.target, and that target is
  # out of multi-user's ordering (see `targetUnit`), so ordering the target
  # after recovery delays only the add-on's own target. It is only ORDERED
  # after the store mount (`After=`), never `Requires=` it -- a missing
  # store must still let it run and report `degraded`. A recovery may
  # replay a switch and revert it, each confirm capped at
  # `BootConfirmCapSec`, hence the timeout; a recovery that is killed leaves its marker for the next boot. For the
  # same reason the binary, which lives in the store, is tested before it
  # is executed: with the store gone the shell reports `degraded` itself
  # instead of the unit failing silently with ENOENT. `reassert --boot`
  # always exits 0. No network: it needs none, and its health probes run
  # in the host's namespaces through PID 1.
  when mutated("reassert-required-by-boot"):
    # The falsifying mutation: in the base's boot path, and requiring the
    # store mount, so a missing store fails the unit before it can report.
    let unitDeps = "Requires=repro-store.mount\n" &
                   "After=local-fs.target repro-store.mount\n"
    let wantedBy = "multi-user.target"
  else:
    # After the secrets unit (its own step 3 then never races it); in the
    # `secrets-after-recovery` build the order is the other way round,
    # and both at once would be a cycle.
    let secretsOrder = when mutated("secrets-after-recovery"): ""
                       else: " " & SecretsUnit
    let unitDeps = "After=local-fs.target repro-store.mount" & secretsOrder &
                   "\n" & "Before=repro-addon.target\n"
    let wantedBy = "repro-addon.target"
  "[Unit]\n" &
  "Description=Reprobuild add-on boot-time re-assertion\n" &
  unitDeps &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "RemainAfterExit=yes\n" &
  "TimeoutStartSec=" & $ReassertTimeoutMin & "min\n" &
  # The fallback also rewrites the report, so a stale `ok` from an earlier
  # boot is never what an operator reads.
  "ExecStart=/bin/sh -c 'if [ -x " & reproExe & " ]; then exec " & reproExe &
    " system addon reassert --boot; else echo repro-addon reassert: " &
    "degraded: the add-on binary " & reproExe & " is unavailable, the " &
    "store is missing or unreadable; echo repro-addon reassert: degraded, " &
    "the store is missing or unreadable > " & ReassertReportPath & "; fi'\n" &
  # The apply unit's confinement, and no network (§7.7; threat model G16).
  privilegedConfinement(network = mutated("reassert-has-network"),
                        homeReadOnly = homeReadOnly) &
  NoSwapLine &
  "\n" &
  "[Install]\n" &
  "WantedBy=" & wantedBy & "\n"

proc bootConfirmUnit*(reproExe: string; homeReadOnly = false): string =
  ## The boot-confirm unit (§13 decision 157; A9 review round 16, finding
  ## 12). Every floored unit is ordered after the re-assertion (decision
  ## 144), so a switch replayed inside it cannot confirm a floored unit's
  ## health: the unit cannot start until the replay returns. The
  ## re-assertion therefore leaves such a switch to this unit
  ## (``reassert.recoverPendingSwitch``): ordered after the re-assertion, it
  ## replays the switch the way ``repro system addon recover`` does, with
  ## blocking starts and the confirm, once the floored units can start.
  ## The switch's own holds keep its units down until its check passes;
  ## until the replay writes them, the boot-hold unit's do. Its starts are
  ## queued, never waited for, and nothing is ordered after it: a unit
  ## ordered after it would wait for the replay that starts it. Wanted by
  ## the add-on's target, which multi-user.target does not wait for
  ## (``targetUnit``), and not ordered before it; conditioned on the
  ## pending marker, so a boot with nothing pending skips it. The
  ## re-assertion's confinement and bound.
  "[Unit]\n" &
  "Description=Reprobuild add-on boot-time confirm of a replayed switch\n" &
  "After=local-fs.target repro-store.mount " & ReassertUnit & "\n" &
  "ConditionPathExists=" & PendingMarkerPath & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "RemainAfterExit=yes\n" &
  "TimeoutStartSec=" & $ReassertTimeoutMin & "min\n" &
  "ExecStart=/bin/sh -c 'if [ -x " & reproExe & " ]; then exec " & reproExe &
    " system addon boot-confirm; else echo repro-addon boot-confirm: the " &
    "add-on binary " & reproExe & " is unavailable; fi'\n" &
  # ``homeReadOnly``: on an Omarchy base, as the re-assert unit (its
  # replay verifies the post-update hook in the account's home).
  privilegedConfinement(network = false, homeReadOnly = homeReadOnly) &
  NoSwapLine &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

const
  MinimalHoldText* = MinimalStartHoldText
    ## The hold the boot-hold script writes (A9 review round 20: always,
    ## straight from the record): the start hold's always-failing
    ## assertion and nothing else. ``boot_holds.releaseBootHolds`` lifts it
    ## as it lifts the start hold, and the effective-unit check takes it
    ## for the add-on's own (``effective_floor.isAddonHold``).
  ConservativeHoldDir* = "/etc/systemd/system"
    ## Where the units the add-on installs live: when the record cannot be
    ## read, every socket, timer and path unit here is held.

proc essentialActivatorPattern*(): string =
  ## The shell ``case`` pattern of the socket, timer and path units among
  ## A13's essential units (``repro_infra/apply.EssentialUnits``, §13
  ## decision 177: an essential unit is never held) -- the one list, read
  ## here, not a copy: the conservative boot hold never holds the
  ## management path (an administrator's ``ssh.socket`` override on a base
  ## that socket-activates sshd) or the add-on's own timer (A9 review round
  ## 18, L2).
  var names: seq[string]
  when not mutated("conservative-hold-holds-essential"):
    for u in EssentialUnits:
      if u.endsWith(".socket") or u.endsWith(".timer") or u.endsWith(".path"):
        names.add(u)
  if names.len == 0: names.add("x-repro-addon-none")
  names.join("|")

proc bootHoldScript*(): string =
  ## The boot-hold unit's shell step, as ``/bin/sh -c`` runs it (``$``
  ## not yet doubled for systemd). It fails closed (§13 decision 172 as
  ## amended 2026-11-17 by the owner on A9 review round 20): every path
  ## logs a line of its own, and either every unit it must hold is held
  ## and systemd has loaded the holds, or the unit does not finish in
  ## time and fails, so ``sysinit.target`` -- which requires it -- is
  ## never reached with an activator free.
  ##
  ## - ``sysinit.target`` already reached (an apply that starts the unit):
  ##   nothing, said so.
  ## - The list of drop-in directories is the pending switch's record,
  ##   read where it lies; a record that is absent (a pending marker with
  ##   no record), not a regular file (a link, a directory) or unreadable
  ##   is not trusted, and every socket, timer and path unit in
  ##   ``/etc/systemd/system`` but the essential ones is held instead
  ##   (A9 review rounds 17, finding 9, and 20). A record with no line
  ##   holds nothing, said so: the switch had no start hold.
  ## - Each listed line must be ``<unit>.d`` in the characters a unit name
  ##   uses (letters, digits, ``@ . _ : -``); any other line is skipped and
  ##   logged, so the list never steers a write outside the runtime unit
  ##   directory.
  ## - Each hold is ``MinimalHoldText`` (``[Unit]`` and
  ##   ``AssertPathExists=!/``), written straight away: no copy and no
  ##   digest of the switch's hold text first, so the writes are the fast
  ##   part and the reload the only slow step. Its path is listed for the
  ##   re-assertion to lift (``releaseBootHolds``) BEFORE it is written, so
  ##   a hold is never there unlisted. A hold that cannot be written (its
  ##   directory cannot be made, or is a link) is logged and counted.
  ## - systemd is reloaded once, bounded by ``timeout 30``.
  ## - A hold not written, or a reload that failed, leaves an activator
  ##   free: the script then logs why and waits, so the unit overruns
  ##   ``TimeoutStartSec=`` and fails, and ``sysinit.target`` with it --
  ##   the boot stops rather than starting an activator unheld (the
  ##   boot-freeze residual the owner accepted in decision 172). Every
  ##   path the script means exits 0, and the unit has no ``-`` prefix
  ##   (decision 172 as amended 2026-11-21): a kill, a failed exec or a
  ##   listing of the units to hold that fails (the conservative branch
  ##   reads ``ls``'s status) fails the unit too.
  ##
  ## Absolute paths for every tool; ``set -f`` so no expansion globs. No
  ## double quote, ``#``, brace or backslash: the canonical profile text
  ## carries the unit inline (``assertInlineSafe``), so ``$d`` cannot be
  ## quoted and is validated to characters that need none. No single quote
  ## either: the script is one single-quoted ``ExecStart=`` argument, and
  ## systemd joins ``'a''b'`` into ``ab`` (systemd.syntax(7), "Quoting").
  let rt = RuntimeUnitDirPath
  let h = rt & "/$d/" & StartHoldFileName
  let l = "/run/repro-addon/boot-hold-list"
  let w = BootHoldsWrittenList
  let say = "echo repro-addon boot-holds: "
  # The fail-closed wait: longer than TimeoutStartSec=, so systemd ends it
  # and fails the unit.
  let failClosed = "exec /usr/bin/sleep " & $(BootHoldTimeoutSec * 2)
  # The units to hold conservatively. A failed listing is not "nothing to
  # hold" (A9 review round 21, M4): ``&&`` makes ``ls``'s status the
  # status of the subshell that writes the list, which then takes the
  # fail-closed path, and so does a line of the list that cannot be
  # written (round 22). The subshell's ``exit 1`` is the script's only
  # non-zero exit, and it ends the subshell, not the script.
  let conservative =
    when mutated("boot-hold-ls-failure-ignored"):
      # FALSIFYING MUTATION: round 20's loop over the listing's output,
      # whose status nothing reads.
      "for u in $(/usr/bin/ls -1 " & ConservativeHoldDir & "); do case $u in " &
      essentialActivatorPattern() & ") continue;; " &
      "*.socket|*.timer|*.path) echo $u.d;; esac; done"
    elif mutated("boot-hold-list-write-failure-ignored"):
      # FALSIFYING MUTATION: round 21's loop, whose status is its last
      # command's, so a write that failed for an earlier unit is hidden
      # when the last entry is essential or no activator.
      "us=$(/usr/bin/ls -1 " & ConservativeHoldDir & ") && " &
      "for u in $us; do case $u in " &
      essentialActivatorPattern() & ") continue;; " &
      "*.socket|*.timer|*.path) echo $u.d;; esac; done"
    else:
      # ``|| exit 1`` leaves the subshell at the first line it cannot
      # write (A9 review round 22): its status is then that failure, not
      # the last entry's.
      "us=$(/usr/bin/ls -1 " & ConservativeHoldDir & ") && " &
      "for u in $us; do case $u in " &
      essentialActivatorPattern() & ") continue;; " &
      "*.socket|*.timer|*.path) echo $u.d || exit 1;; esac; done"
  let recordAbsent =
    when mutated("boot-hold-record-absent-skips"):
      # FALSIFYING MUTATION: round 19's script -- a pending marker with no
      # record exits at once, holding nothing.
      "exit 0"
    else:
      say & "the pending marker is there but the record is absent: holding " &
        "every socket, timer and path unit in " & ConservativeHoldDir &
        " but the essential ones; src=c"
  let reload =
    "/usr/bin/timeout 30 /usr/bin/systemctl daemon-reload"
  let afterReload =
    when mutated("boot-hold-reload-failure-passes"):
      # FALSIFYING MUTATION: round 19's script -- a failed reload is logged
      # and the unit succeeds with the holds on disk but not loaded.
      "if [ $n -gt 0 ]; then " & reload & " || " & say &
        "systemd was not reloaded; fi; " &
      say & "held $n unit drop-in directories; exit 0"
    else:
      "if [ $f -gt 0 ]; then " & say & "$f of the holds could not be written: " &
        "failing the unit so sysinit.target is not reached with an activator " &
        "free; " & failClosed & "; fi; " &
      "if [ $n -eq 0 ]; then " & say & "no unit is listed: nothing to hold; " &
        "exit 0; fi; " &
      "if " & reload & "; then " & say & "held $n unit drop-in directories, " &
        "systemd reloaded; exit 0; fi; " &
      say & "wrote $n holds but systemd was not reloaded: failing the unit so " &
        "sysinit.target is not reached with the holds unloaded; " & failClosed
  # One hold: listed first, then written (A9 review round 20).
  let writeOne =
    when mutated("boot-hold-holds-after-slow-step"):
      # FALSIFYING MUTATION: the hold is written only after the slow step
      # (here a reload per hold, as the copy and digest of round 19 were
      # before the writes), so an overrun leaves holds unwritten.
      reload & "; echo " & h & " >> " & w & "; echo [Unit] > " & h &
        " && echo " & StartHoldAssertion & " >> " & h
    else:
      "echo " & h & " >> " & w & "; echo [Unit] > " & h &
        " && echo " & StartHoldAssertion & " >> " & h
  "set -f; " &
  "if /usr/bin/systemctl is-active -q sysinit.target; then " & say &
    "sysinit.target is already active: nothing to put back; exit 0; fi; " &
  "r=" & BootHoldRecordPath & "; l=" & l & "; " &
  "/usr/bin/mkdir -p /run/repro-addon || " & say & "cannot make /run/repro-addon; " &
  "src=r; " &
  "if [ -L $r ]; then " & say & "the record is a link: holding every socket, " &
    "timer and path unit in " & ConservativeHoldDir & " but the essential ones; src=c; " &
  "elif [ ! -e $r ]; then " & recordAbsent & "; " &
  "elif [ ! -f $r ] || [ ! -r $r ]; then " & say & "the record is not a readable " &
    "regular file: holding every socket, timer and path unit in " &
    ConservativeHoldDir & " but the essential ones; src=c; fi; " &
  "if ( if [ $src = c ]; then " & conservative & "; else /usr/bin/cat $r; fi ) > $l; " &
    "then :; else " & say & "cannot list the units to hold or write the list " & l &
    ": failing the unit " &
    "so sysinit.target is not reached with an activator free; " & failClosed & "; fi; " &
  "n=0; f=0; " &
  "while read -r d; do case x$d in x|x.*|*[!A-Za-z0-9@._:-]*) " & say &
    "skipped the record line $d; continue;; x*.d) ;; *) " & say &
    "skipped the record line $d; continue;; esac; " &
  "if [ -L " & rt & "/$d ] || ! /usr/bin/mkdir -p " & rt & "/$d; then " & say &
    "cannot make " & rt & "/$d; f=$((f+1)); continue; fi; " &
  "if " & writeOne & "; then n=$((n+1)); else " & say & "cannot write " & h &
    "; f=$((f+1)); fi; " &
  "done < $l; " &
  afterReload

proc bootHoldUnit*(): string =
  ## The boot-hold unit (§13 decision 159; A9 review round 15):
  ## while a switch is pending -- a revert whose persistent hold could not
  ## be written, a switch a reset cut short -- its start holds were in
  ## ``/run``, which a reboot empties. The re-assertion that replays the
  ## switch runs late, after ``basic.target``, and a socket, path or timer
  ## unit in ``sockets.target`` / ``timers.target`` / ``paths.target``
  ## cannot be ordered after it (they are ordered before ``basic.target``,
  ## and the re-assertion after it: a cycle). So this unit runs before
  ## ``sysinit.target``, which every one of them follows by default
  ## dependencies (systemd.special(7): "sysinit.target ... pulled in and
  ## ordered before ... sockets.target, timers.target, paths.target"), and
  ## copies the holds the pending switch recorded back into place
  ## (``boot_holds``), then reloads systemd once.
  ##
  ## It runs the base's ``/bin/sh``, not the add-on binary: the store's
  ## binary is the one the host was bootstrapped with, and a host an
  ## earlier engine bootstrapped gets this unit from a later engine's
  ## apply (generation 0's upgrade path), so it must not need a verb the
  ## store binary may lack. ``DefaultDependencies=no``: the default
  ## ``After=sysinit.target`` would put it on the wrong side. It needs local
  ## file systems only -- the record under ``/var/lib``, the holds under
  ## ``/run``. Without a pending marker the condition skips it, so a host
  ## with nothing pending boots as it did before.
  let order =
    when mutated("boot-hold-after-sysinit"):
      # FALSIFYING MUTATION: ordered after sysinit.target, so the
      # activators start beside it rather than after it.
      "After=local-fs.target sysinit.target\nBefore=shutdown.target\n"
    else:
      "After=local-fs.target\nBefore=sysinit.target shutdown.target\n"
  "[Unit]\n" &
  "Description=Reprobuild add-on boot-time start holds\n" &
  # A [Unit] key (systemd.unit(5)): only a dependency, such as shutdown's
  # Conflicts=, stops it; see the [Service] comment below.
  "RefuseManualStop=yes\n" &
  "DefaultDependencies=no\n" &
  order &
  "Conflicts=shutdown.target\n" &
  "ConditionPathExists=" & PendingMarkerPath & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  # Not RemainAfterExit=: once it has run it is inactive, so nothing a
  # switch plans ever restarts it, and a stop of it -- which, required by
  # sysinit.target, would stop every unit that requires sysinit.target --
  # is refused unless a dependency asks for it, as shutdown's Conflicts=
  # does (systemd.unit(5), RefuseManualStop=; §13 decision 172).
  "RemainAfterExit=no\n" &
  "TimeoutStartSec=" & $BootHoldTimeoutSec & "\n" &
  # systemd expands $NAME in ExecStart= (systemd.service(5), "Command
  # lines"); $$ passes a single $ to the shell.
  # No ``-`` prefix (§13 decision 172 as amended 2026-11-21 by the owner,
  # A9 review round 21, M4): every path the script means exits 0, so a
  # script killed by a signal, an exec that fails (127) or any other
  # unexpected exit fails the unit, and sysinit.target with it; ``-``
  # turned each of those into success (measured on systemd 260). No outer
  # ``timeout`` (round 20): an overrun, or the wait the script chooses when
  # a hold or the reload failed, is ended by TimeoutStartSec=.
  (when mutated("boot-hold-outer-timeout"):
     # FALSIFYING MUTATION: round 19's wrapper -- an overrun is killed by
     # ``timeout`` and the ``-`` prefix reports success.
     "ExecStart=-/usr/bin/timeout -k 5 " & $(BootHoldTimeoutSec - 15) & " /bin/sh -c '"
   elif mutated("boot-hold-dash-prefix"):
     # FALSIFYING MUTATION: round 20's ``-``, under which a signal kill or a
     # failed exec reports success.
     "ExecStart=-/bin/sh -c '"
   else: "ExecStart=/bin/sh -c '") &
    bootHoldScript().replace("$", "$$") & "'\n" &
  # Its own floor (CONF-1): it reads the state directory, writes under
  # /run only, and reloads systemd over its private socket, which checks
  # the peer's uid, not a capability -- so no capability at all. No
  # network. Not set, and why, in the unit itself (systemd ignores an X-
  # key): PrivateTmp= (the /tmp mounts it needs are not up before
  # sysinit.target), PrivateUsers= (its writes are root's).
  "NoNewPrivileges=yes\n" &
  "CapabilityBoundingSet=\n" &
  "ProtectSystem=strict\n" &
  "ReadWritePaths=/run\n" &
  "ProtectHome=yes\n" &
  "PrivateDevices=yes\n" &
  "ProtectKernelTunables=yes\n" &
  "ProtectKernelModules=yes\n" &
  "ProtectKernelLogs=yes\n" &
  "ProtectControlGroups=yes\n" &
  "ProtectClock=yes\n" &
  "ProtectHostname=yes\n" &
  "ProtectProc=invisible\n" &
  "ProcSubset=pid\n" &
  "RestrictNamespaces=yes\n" &
  "RestrictRealtime=yes\n" &
  "RestrictSUIDSGID=yes\n" &
  "LockPersonality=yes\n" &
  "MemoryDenyWriteExecute=yes\n" &
  "SystemCallArchitectures=native\n" &
  "SystemCallFilter=@system-service\n" &
  "SystemCallErrorNumber=EPERM\n" &
  "PrivateNetwork=yes\n" &
  "IPAddressDeny=any\n" &
  "RestrictAddressFamilies=AF_UNIX\n" &
  "UMask=0022\n" &
  "X-Repro-Floor-Unset=PrivateTmp: the /tmp mounts are not up before " &
    "sysinit.target; PrivateUsers: its writes are root's\n" &
  "\n" &
  "[Install]\n" &
  # RequiredBy=, not WantedBy=: a job sysinit.target requires matters to
  # the boot's anchor (multi-user.target requires basic.target, which
  # requires sysinit.target), and systemd never deletes such a job to
  # break an ordering cycle -- it deletes one that does not matter, or
  # fails the transaction (``transaction_verify_order_one()``,
  # src/core/transaction.c, https://github.com/systemd/systemd/blob/v257/src/core/transaction.c;
  # §13 decision 172, A9 review round 17, finding 2).
  (when mutated("boot-hold-wanted"):
     # FALSIFYING MUTATION: wanted only, so a cycle may delete its job.
     "WantedBy=sysinit.target\n"
   else:
     "RequiredBy=sysinit.target\n")

proc secretsUnit(reproExe: string): string =
  # Boot-time secrets (§7.7, §10.3): re-materialise the current
  # generation's secrets into the tmpfs from the retained envelope, before
  # the units that load them start. A unit with `credentials` wants this
  # unit and is ordered after it (`SecretsOrderingUnit` in
  # `repro_infra/profile`), and such a unit is wanted by multi-user.target,
  # so THIS unit is on the base's boot path. It is therefore bounded and
  # waits for nothing slow: no recovery (the re-assert unit is ordered
  # after it, not before), no network, no lock wait (it tries the host
  # apply lock once and, when an apply holds it, leaves the secrets to that
  # apply), and a start timeout of a minute. It never fails the boot
  # transaction: like the re-assert unit it tests the store binary before
  # running it, and the verb always exits 0; a secret it cannot materialise
  # is reported, and the unit that loads it then fails to start, which the
  # re-assert unit reports as `degraded`.
  when mutated("secrets-after-recovery"):
    # The falsifying mutation: the secrets step waits for the boot
    # recovery, so every unit that loads credentials does too -- the
    # ordering A7 first shipped (credential units `After=` the re-assert
    # unit) -- and multi-user.target with them.
    let order = "After=local-fs.target repro-store.mount " & ReassertUnit &
                "\nBefore=repro-addon.target\n"
  else:
    let order = "After=local-fs.target repro-store.mount\n" &
                "Before=" & ReassertUnit & " repro-addon.target\n"
  # Default dependencies (after basic.target, so after sockets.target and
  # the system bus's socket): the secrets ramfs is mounted in the host's
  # mount namespace by a transient unit (`runInHostNamespaces`, i.e.
  # systemd-run), which needs the system bus. Measured on Debian 12/13 and
  # Ubuntu 24.04 with `DefaultDependencies=no`: "Failed to connect to
  # system scope bus via local transport", and every credential unit
  # failed. A unit with credentials is an ordinary service, after
  # basic.target itself, so this costs it nothing.
  "[Unit]\n" &
  "Description=Reprobuild add-on secrets for this boot\n" &
  order &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "RemainAfterExit=yes\n" &
  "TimeoutStartSec=" & $SecretsUnitTimeoutSec & "s\n" &
  "ExecStart=/bin/sh -c 'if [ -x " & reproExe & " ]; then exec " & reproExe &
    " system addon secrets --boot; else echo repro-addon secrets: " &
    "degraded: the add-on binary " & reproExe & " is unavailable; fi'\n" &
  # The re-assert unit's confinement: the apply unit's, no network.
  privilegedConfinement(network = false) &
  NoSwapLine &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

const
  AptHookTimeoutSeconds* = 60
    ## How long the apt hook lets one verification run (spec §7.8). At the
    ## deadline the hook's watchdog sends SIGTERM to the verification's
    ## whole process group, and SIGKILL five seconds later.
  AptHookKillGraceSeconds* = 5
  AptHookLogPath* = "/var/lib/repro/system/addon/apt-hook.log"
    ## The hook's event log: one line per event, ``<UTC time> <kind>
    ## <detail>``. The wrapper appends ``verify-missing``,
    ## ``verify-failed`` and ``verify-timeout``; the verification appends
    ## its findings (``apt_hook.nim``), and rotates the file at
    ## ``apt_hook.AptHookLogMaxBytes``. Plain text, not JSON, because the
    ## wrapper is a shell command inside an apt.conf string, which cannot
    ## carry a double quote.
  AptHookSetsidTool* = "/usr/bin/setsid"     ## util-linux (Essential)
  AptHookLoggerTool* = "/usr/bin/logger"     ## bsdutils / util-linux

type
  BoundedHook* = object
    ## What distinguishes one report-only package-manager hook from another
    ## (spec §7.8; the apt hook, the ALPM hook, and the root side of the
    ## Omarchy post-update hook, §4.3.2): everything else -- the session,
    ## the watchdog, the event log line, ``exit 0`` -- is one command, so a
    ## fix to the bound reaches every hook at once.
    verifyFlag*: string     ## ``--after-dpkg`` | ``--after-pacman`` | ...
    pidName*: string        ## the verification's ``$0``; also its /run file
    tag*: string            ## the journal identifier
    label*: string          ## the journal message's prefix
    withoutTimeout*: bool   ## falsifying mutations only (``mutations.nim``)
    withoutExit0*: bool

const
  AptBoundedHook* = BoundedHook(verifyFlag: "--after-dpkg",
    pidName: "repro-addon-hook", tag: "repro-addon-apt-hook",
    label: "repro-addon apt hook",
    withoutTimeout: mutated("apt-hook-without-timeout"),
    withoutExit0: mutated("apt-hook-without-exit0"))

proc boundedHookCommand*(reproExe: string; hook: BoundedHook;
                         timeoutSeconds = AptHookTimeoutSeconds;
                         logPath = AptHookLogPath;
                         setsidTool = AptHookSetsidTool;
                         loggerTool = AptHookLoggerTool;
                         pidDir = "/run"): string =
  ## The shell command of a report-only package-manager hook (apt runs the
  ## apt hook's with ``/bin/sh -c``; ALPM runs the ALPM hook's as
  ## ``/bin/sh -c "..."``). Report-only by construction (threat model G19,
  ## T39, G43, T45):
  ##
  ## - the verification runs as its own session and process group
  ##   (``setsid``), and the test for its binary runs inside it, so even a
  ##   store that hangs on ``stat`` is bounded;
  ## - a watchdog, a second group, kills the verification's whole group
  ##   at the deadline (SIGTERM, then SIGKILL after five seconds), so a
  ##   verification that ignores SIGTERM or leaves children still ends and
  ##   nothing of it keeps apt's or ``unattended-upgrades``' terminal open.
  ##   The deadline does not use ``timeout(1)``: uutils' ``timeout`` (Ubuntu
  ##   26.04's coreutils) signals only its child, not the child's group
  ##   (measured 2026-10-31, uutils 0.10.0: a grandchild survived ``-k``);
  ## - a non-clean outcome is first appended to the hook's event log, then
  ##   sent to the journal by a ``logger`` the hook does not wait for; the
  ##   command ends in ``exit 0`` whatever happened.
  ##
  ## It uses no double quote and no backslash: apt.conf(5) strings carry
  ## neither, and an ALPM ``Exec`` carries it inside double quotes, where
  ## libalpm's word splitting treats a backslash as an escape
  ## (alpm-hooks(5), "Exec"). Everything but ``reproExe`` and ``hook`` is a
  ## parameter only for the hermetic test, which runs this very command on
  ## a build host whose tools live elsewhere; generation 0 uses the
  ## defaults.
  let t = $timeoutSeconds
  let g = $AptHookKillGraceSeconds
  # The verification's shell records its own pid -- its session's and
  # process group's id -- in ``$f``: ``setsid`` forks first when its
  # caller leads a process group, so the background job's pid is not
  # always the group's (measured on a NixOS build host; ``-w`` keeps the
  # job's exit status the verification's either way).
  # ``$f`` is on ``/run`` (tmpfs, always writable by root): the deadline
  # must not depend on the state directory being writable.
  let verify = "f=" & pidDir & "/" & hook.pidName & ".$$; rm -f $f; " &
    setsidTool & " -w /bin/sh -c " &
    "'echo $$ > $2; [ -x $1 ] || exit 127; exec $1 system addon verify " &
    hook.verifyFlag & "' " & hook.pidName & " $r $f & p=$!; "
  let watchdog =
    if hook.withoutTimeout:
      # FALSIFYING MUTATION: no deadline; a hung verification stalls the
      # package manager.
      "w=0; "
    else:
      # The watchdog acts only while the verification's job (``$p``) is
      # alive -- the hook kills the watchdog as soon as it has ended, so a
      # watchdog that outlives it cannot signal a group whose id a later
      # process reused -- and it signals the group named in ``$f``, or ``$p``
      # itself when ``$f`` is empty or missing (``/run`` full): a background
      # job of a non-interactive shell never leads a process group, so
      # ``setsid`` did not fork and ``$p`` is the group's id.
      setsidTool & " -w /bin/sh -c 'sleep $1; kill -0 $3 2>/dev/null || exit 0; " &
        "g=$(cat $2 2>/dev/null); [ -z $g ] && g=$3; kill -TERM -$g; " &
        "sleep " & g & "; kill -0 $3 2>/dev/null || exit 0; kill -KILL -$g' " &
        hook.pidName & "-watchdog " & t & " $f $p </dev/null >/dev/null 2>&1 & w=$!; "
  let ending =
    if hook.withoutExit0:
      # FALSIFYING MUTATION: the verification's status is the hook's, so a
      # failing or timed-out verification fails the package manager's
      # caller.
      "exit $c"
    else:
      "exit 0"
  "r=" & reproExe & "; l=" & logPath & "; " & verify & watchdog &
    "wait $p; c=$?; [ $w = 0 ] || kill -KILL $w 2>/dev/null; rm -f $f; " &
    "case $c in 0) ;; 127) k=verify-missing ;; " &
    "137|143) k=verify-timeout ;; *) k=verify-failed ;; esac; " &
    "if [ $c != 0 ]; then " &
    "echo $(date -u +%Y-%m-%dT%H:%M:%SZ) $k exit=$c timeout=" & t &
    "s >> $l 2>/dev/null; " &
    loggerTool & " -t " & hook.tag & " -p user.warning " &
    hook.label & ": $k exit=$c timeout=" & t & "s " &
    "</dev/null >/dev/null 2>&1 & fi; " & ending

proc aptHookCommand*(reproExe: string;
                     timeoutSeconds = AptHookTimeoutSeconds;
                     logPath = AptHookLogPath;
                     setsidTool = AptHookSetsidTool;
                     loggerTool = AptHookLoggerTool;
                     pidDir = "/run"): string =
  ## The shell command of the ``DPkg::Post-Invoke`` hook (A10): the bounded
  ## command above with the apt hook's names. Its bytes are A10's: the apt
  ## hook of an existing host is not re-rendered.
  boundedHookCommand(reproExe, AptBoundedHook, timeoutSeconds, logPath,
                     setsidTool, loggerTool, pidDir)

proc aptHook*(reproExe: string): string =
  ## ``/etc/apt/apt.conf.d/90repro-addon`` (spec §7.8).
  "// Reprobuild add-on: report-only verification after every dpkg run.\n" &
  "// It never fails or stalls dpkg: the verification is bounded by a\n" &
  "// " & $AptHookTimeoutSeconds & " s deadline over its whole process " &
    "group and the command always\n" &
  "// exits 0; a missing, failing or hung verification is recorded in\n" &
  "// " & AptHookLogPath & " and the journal.\n" &
  "DPkg::Post-Invoke { \"" & aptHookCommand(reproExe) & "\"; };\n"

const
  AlpmHookPath* = "/etc/pacman.d/hooks/90-repro-addon.hook"
    ## The ALPM hook (spec §7.8; milestone AR6). A hook in
    ## ``/etc/pacman.d/hooks`` replaces a packaged hook of the same file
    ## name in ``/usr/share/libalpm/hooks`` (alpm-hooks(5): the first
    ## ``HookDir`` that has a name wins), so the preflight refuses a base
    ## where a package ships either path (``AlpmHookPackagedPaths``), and
    ## the verification reports one that arrives later (``alpm_hook.nim``).
  AlpmHookPackagedPaths* = ["/usr/share/libalpm/hooks/90-repro-addon.hook",
                            AlpmHookPath]
    ## Where a package's hook of the add-on's name would be: pacman's
    ## default ``HookDir`` and the add-on's own path.
  AlpmHookLogPath* = "/var/lib/repro/system/addon/alpm-hook.log"
    ## The ALPM hook's event log, in the apt hook's format
    ## (``AptHookLogPath``).
  AlpmBoundedHook* = BoundedHook(verifyFlag: "--after-pacman",
    pidName: "repro-addon-alpm-hook", tag: "repro-addon-alpm-hook",
    label: "repro-addon alpm hook",
    withoutTimeout: mutated("alpm-hook-without-timeout"),
    withoutExit0: mutated("alpm-hook-without-exit0"))
  OmarchyHookRel* = ".config/omarchy/hooks/post-update.d/90-repro-addon"
    ## The Omarchy post-update hook, relative to the ``omarchyAccount``'s
    ## home (spec §4.3.2): ``omarchy-hook post-update`` runs every file in
    ## ``post-update.d`` not ending in ``.sample``, with ``bash``, as the
    ## account that ran ``omarchy update``.
  OmarchyHookLogPath* = "/var/lib/repro/system/addon/omarchy-hook.log"
    ## The root side's event log (``verify-missing``, ``-failed``,
    ## ``-timeout`` and the verification's findings). ``verify-unprivileged``
    ## cannot be written there -- the account cannot write under
    ## ``/var/lib/repro`` -- and goes to the account's journal only.
  OmarchyHookTag* = "repro-addon-omarchy-hook"
  OmarchyBoundedHook* = BoundedHook(verifyFlag: "--after-base-update",
    pidName: "repro-addon-omarchy-hook", tag: OmarchyHookTag,
    label: "repro-addon omarchy hook",
    withoutTimeout: mutated("omarchy-hook-without-timeout"),
    withoutExit0: false)
  OmarchyHookSudoTool* = "/usr/bin/sudo"
  OmarchyHookTrueTool* = "/usr/bin/true"

proc alpmHookCommand*(reproExe: string): string =
  ## The ALPM hook's command: the bounded command with the ALPM hook's
  ## names and log.
  boundedHookCommand(reproExe, AlpmBoundedHook, logPath = AlpmHookLogPath)

proc alpmHook*(reproExe: string): string =
  ## ``/etc/pacman.d/hooks/90-repro-addon.hook`` (spec §7.8): after every
  ## transaction (``When = PostTransaction``, which cannot abort it), for
  ## every package and operation, the bounded verification. pacman waits
  ## for a post-transaction hook while it holds its database lock, so the
  ## bound is what keeps a hung verification from stalling every later
  ## pacman run and ``omarchy update`` (threat model T45). ``Exec`` is
  ## split by libalpm into words, a double-quoted run being one word
  ## (alpm-hooks(5)); the command carries neither a double quote nor a
  ## backslash (``boundedHookCommand``).
  let cmd = alpmHookCommand(reproExe)
  doAssert '"' notin cmd and '\\' notin cmd
  "# Reprobuild add-on: report-only verification after every pacman\n" &
  "# transaction. It never fails or stalls pacman: the verification is\n" &
  "# bounded by a " & $AptHookTimeoutSeconds & " s deadline over its whole " &
    "process group and the\n" &
  "# command always exits 0; a missing, failing or hung verification is\n" &
  "# recorded in " & AlpmHookLogPath & " and the journal.\n" &
  "[Trigger]\n" &
  "Operation = Install\n" &
  "Operation = Upgrade\n" &
  "Operation = Remove\n" &
  "Type = Package\n" &
  "Target = *\n" &
  "\n" &
  "[Action]\n" &
  "Description = Reprobuild add-on: report-only verification of its objects\n" &
  "When = PostTransaction\n" &
  "Exec = /bin/sh -c \"" & cmd & "\"\n"

proc omarchyHookPath*(home: string): string =
  ## ``<home>/.config/omarchy/hooks/post-update.d/90-repro-addon``.
  home.strip(leading = false, chars = {'/'}) & "/" & OmarchyHookRel

proc omarchyHookScript*(reproExe: string;
                        timeoutSeconds = AptHookTimeoutSeconds;
                        logPath = OmarchyHookLogPath;
                        setsidTool = AptHookSetsidTool;
                        loggerTool = AptHookLoggerTool;
                        sudoTool = OmarchyHookSudoTool;
                        trueTool = OmarchyHookTrueTool): string =
  ## The post-update hook (spec §4.3.2; §13 decision 95). ``omarchy-hook``
  ## runs it with ``bash`` as the account, inside ``omarchy update``'s
  ## ``script(1)`` session, so ``sudo -n`` usually finds the update's
  ## cached credential.
  ##
  ## The bounded command runs on the ROOT side of ``sudo``: a watchdog the
  ## account ran could not signal the root verification's process group,
  ## so the whole bounded command -- session, watchdog, event log -- is
  ## given to a root ``/bin/sh`` on its standard input. ``sudo -n`` never
  ## prompts; the root side always exits 0 within the deadline plus the
  ## kill grace. When ``sudo -n`` fails (the probe, or the command itself)
  ## the hook prints ``verify-unprivileged`` and sends it to the account's
  ## journal under ``repro-addon-omarchy-hook``; the re-assert unit and the
  ## next plan report the drift instead (decision 95). Always ``exit 0``.
  ## The parameters other than ``reproExe`` exist for the hermetic test.
  let root = boundedHookCommand(reproExe, OmarchyBoundedHook, timeoutSeconds,
                                logPath, setsidTool, loggerTool)
  let unprivileged =
    when mutated("omarchy-hook-no-unprivileged-record"):
      # FALSIFYING MUTATION: a failed `sudo -n` leaves no record.
      ""
    else:
      "echo 'repro-addon omarchy hook: verify-unprivileged: sudo -n failed " &
        "(no cached credential); the re-assert unit and the next plan " &
        "report any drift'\n" &
      loggerTool & " -t " & OmarchyHookTag & " -p user.warning " &
        "'repro-addon omarchy hook: verify-unprivileged: sudo -n failed " &
        "(no cached credential)' </dev/null >/dev/null 2>&1 &\n"
  "#!/bin/bash\n" &
  "# Reprobuild add-on: report-only verification after `omarchy update`\n" &
  "# (written by the add-on as root, mode 0644, and removed by its\n" &
  "# uninstall; a change to it is drift the next plan reports).\n" &
  "# It never fails or stalls the update: the verification runs as root\n" &
  "# through `sudo -n` (never a prompt), bounded by a " &
    $timeoutSeconds & " s deadline over\n" &
  "# its whole process group, and this script always exits 0. When\n" &
  "# `sudo -n` fails it records verify-unprivileged in the journal.\n" &
  "if " & sudoTool & " -n " & trueTool & " </dev/null >/dev/null 2>&1 &&\n" &
  "  " & sudoTool & " -n /bin/sh -s <<'REPRO_ADDON_ROOT_EOF'\n" &
  root & "\n" &
  "REPRO_ADDON_ROOT_EOF\n" &
  "then exit 0; fi\n" &
  unprivileged &
  "exit 0\n"

proc renderAgentConf*(a: AgentUnitsInputs): string =
  ## ``/etc/repro/agent.conf``: ``key = value`` lines, ``#`` comments.
  result = "# Reprobuild add-on: the deploy agent's target and manifest sources.\n"
  result.add("target = " & a.target & "\n")
  for src in a.sources: result.add("source = " & src & "\n")
  if a.profileCompiler.len > 0:
    result.add("profile-compiler = " & a.profileCompiler & "\n")

proc renderAgentHosts*(a: AgentUnitsInputs): string =
  ## The fetch unit's private ``/etc/hosts``.
  result = "# Reprobuild add-on: the deploy agent's origins, pinned when\n" &
           "# generation 0 was rendered (the fetch unit has no DNS).\n"
  for h in a.hosts: result.add(h.address & " " & h.name & "\n")

const ResolverSocketsHidden* =
  "InaccessiblePaths=-/run/systemd/resolve -/run/nscd -/var/run/nscd\n"
  ## The host's resolver services, reached over AF_UNIX: systemd-resolved's
  ## varlink and D-Bus endpoints (``nss-resolve``) and nscd. The IP filter
  ## never sees those connections, so without this a unit with no network
  ## egress could still have any name resolved -- a DNS channel out
  ## (measured on Debian 13: ``getent hosts`` answered inside the fetch
  ## unit's sandbox). With them hidden, the NSS ``dns`` fallback is a UDP
  ## query the IP filter denies. AF_UNIX itself stays: the apply unit talks
  ## to PID 1 over it, and the fetch unit's profile compiler may use it
  ## locally.

const
  AgentCompileMemoryMax* = "40%"
    ## The ``MemoryMax=`` of every unit that compiles a profile (the fetch
    ## unit, and the engine agent's transient compile unit): a share of the
    ## host's physical memory, which systemd resolves on each host
    ## (systemd.resource-control(5): "a percentage ... of the total
    ## physical memory"), so one unit text bounds a 1 GB Raspberry Pi 2 at
    ## about 400 MB and a larger host proportionally. Past it the kernel
    ## kills the compile in its own control group and the tick reports
    ## it, instead of the host's own services meeting the global OOM
    ## killer. https://www.freedesktop.org/software/systemd/man/latest/systemd.resource-control.html#MemoryMax=bytes
  AgentCompileNice* = 10
    ## The compile yields the CPU to the host's own services, and its
    ## ``CPUWeight=`` / ``IOWeight=`` (``AgentCompileWeight``) to every
    ## default-weight (100) unit.
  AgentCompileWeight* = 20
  AgentCompileOomScoreAdjust* = 500
    ## ``MemoryMax=`` bounds the compile's own control group; it does not
    ## keep the host's global OOM killer off the host's services when the
    ## whole host runs short. A positive ``OOMScoreAdjust=`` makes the
    ## compile the killer's first choice instead (systemd.exec(5)).
    ## https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html#OOMScoreAdjust=

proc agentCompileBounds*(): string =
  ## The resource lines of a unit that compiles a profile.
  "MemoryMax=" & AgentCompileMemoryMax & "\n" &
  "MemorySwapMax=0\n" &
  "Nice=" & $AgentCompileNice & "\n" &
  "CPUWeight=" & $AgentCompileWeight & "\n" &
  "IOWeight=" & $AgentCompileWeight & "\n" &
  "OOMScoreAdjust=" & $AgentCompileOomScoreAdjust & "\n"

const EgressSetSize* = 4096
  ## Elements each refused-destination set holds.

proc renderEgressNft*(allowed: seq[string]): string =
  ## ``/etc/repro/egress.nft``: the add-on's table, replaced as a whole on
  ## every load (declare, delete, define: one transaction), so loading it
  ## twice never duplicates a rule and nothing outside it is touched. It
  ## drops nothing -- the unit's ``IPAddressDeny=`` does that, after the
  ## netfilter output hook -- it counts each refused destination (a dynamic
  ## set with per-element counters), counts all of them, and logs them,
  ## rate-limited, to the kernel log.
  var v4, v6: seq[string]
  for a in allowed:
    if ':' in a: v6.add(a) else: v4.add(a)
  proc elements(xs: seq[string]): string =
    if xs.len == 0: "" else: "\t\telements = { " & xs.join(", ") & " }\n"
  let match = "socket cgroupv2 level 2 \"" & AgentSliceCgroup & "\""
  "# Reprobuild add-on: the deploy agent's egress observer. The add-on's\n" &
  "# only table; it never touches another.\n" &
  "table inet repro_addon_egress\n" &
  "delete table inet repro_addon_egress\n" &
  "table inet repro_addon_egress {\n" &
  "\tset allowed4 {\n\t\ttype ipv4_addr\n" & elements(v4) & "\t}\n" &
  "\tset allowed6 {\n\t\ttype ipv6_addr\n" & elements(v6) & "\t}\n" &
  "\tset refused4 {\n\t\ttype ipv4_addr\n\t\tsize " & $EgressSetSize & "\n" &
    "\t\tflags dynamic\n\t\tcounter\n\t}\n" &
  "\tset refused6 {\n\t\ttype ipv6_addr\n\t\tsize " & $EgressSetSize & "\n" &
    "\t\tflags dynamic\n\t\tcounter\n\t}\n" &
  "\tcounter refused {\n\t}\n" &
  "\tchain output {\n" &
  "\t\ttype filter hook output priority filter - 10; policy accept;\n" &
  # The named counter has a rule of its own, before the set update: when a
  # dynamic set is full, ``update`` stops its rule (NFT_BREAK), and a
  # counter on that rule would stop counting with it (A11 review finding
  # 13). The check compares the two to see packets the sets no longer hold.
  "\t\t" & match & " meta nfproto ipv4 ip daddr != @allowed4 " &
    "counter name \"refused\"\n" &
  "\t\t" & match & " meta nfproto ipv6 ip6 daddr != @allowed6 " &
    "counter name \"refused\"\n" &
  "\t\t" & match & " meta nfproto ipv4 ip daddr != @allowed4 " &
    "update @refused4 { ip daddr }\n" &
  "\t\t" & match & " meta nfproto ipv6 ip6 daddr != @allowed6 " &
    "update @refused6 { ip6 daddr }\n" &
  "\t\t" & match & " meta nfproto ipv4 ip daddr != @allowed4 " &
    "limit rate 10/second log prefix \"repro-addon-egress-refused \" level warn\n" &
  "\t\t" & match & " meta nfproto ipv6 ip6 daddr != @allowed6 " &
    "limit rate 10/second log prefix \"repro-addon-egress-refused \" level warn\n" &
  "\t}\n}\n"

proc agentSliceUnit*(): string =
  "[Unit]\n" &
  "Description=Reprobuild add-on: the deploy agent's fetch slice (egress observer)\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc egressUnit*(nft: string; tableSha256 = ""): string =
  ## ``repro-addon-egress.service``: loads the table and deletes it when
  ## stopped (uninstall stops it). Root with ``CAP_NET_ADMIN`` alone and no
  ## IP socket; ordered before the fetch unit, which requires it, and the
  ## re-assert unit, which checks the table.
  ##
  ## ``tableSha256`` is the SHA-256 of the ``egress.nft`` it loads, carried
  ## in an ``X-`` key, which systemd ignores (systemd.unit(5), "Unit files
  ## may include ... options prefixed with X-"; the canonical profile text
  ## cannot carry a ``#`` comment): a new table (``agent-repin``) is then a changed unit, and
  ## the switch restarts a changed unit, which loads the new table into the
  ## kernel. Without it the unit's bytes stayed the same and the old sets
  ## stayed loaded until a reboot (A11 review round 2).
  ##
  ## The host's ``nftables.service`` (Debian's and Ubuntu's) loads an
  ## ``/etc/nftables.conf`` that begins ``flush ruleset`` at start and
  ## reload, runs ``nft flush ruleset`` at stop, and a package upgrade
  ## try-restarts it: each deletes this table while this unit, which
  ## ``RemainAfterExit=yes``, stays active. So the unit is tied to that
  ## service by reference, within spec §13 decision 43 (the add-on's own
  ## table), with nothing written on the service, a management-path unit:
  ## ``After=`` orders the load after the host's ruleset at boot and in
  ## every shared transaction; ``PartOf=`` carries a restart (and a
  ## try-restart) of it here, which the fetch unit's ``Requires=`` carries
  ## on to a running fetch, and its stop, which stops this unit (before the
  ## flush: stops run in reverse order) and a running fetch until the next
  ## fetch starts this unit again; ``ReloadPropagatedFrom=`` carries its
  ## reload to ``ExecReload=``, which loads the table again (the file
  ## declares, deletes and defines it in one transaction, so a load over a
  ## missing or present table is the same). Not covered: a start of that
  ## service while this unit is active (``systemctl enable --now
  ## nftables`` after bootstrap), or a flush by hand. ``ExecStop=``
  ## tolerates a table such a flush already deleted, so a later stop or
  ## restart of this unit does not end ``failed``. A base without that
  ## service leaves the references unresolved, which systemd ignores.
  ## Reprobuild-pm issue
  ## ``2026-11-16-addon-egress-table-stays-deleted-after-nftables-service-flushes-the-ruleset.md``.
  let load = when mutated("egress-observer-not-installed"): "/bin/true"
             else: nft & " -f " & EgressNftPath
  let hostRuleset = when mutated("egress-unit-ignores-host-ruleset"): ""
                    else:
                      "After=" & HostNftablesUnit & "\n" &
                      "PartOf=" & HostNftablesUnit & "\n" &
                      "ReloadPropagatedFrom=" & HostNftablesUnit & "\n"
  let reload = when mutated("egress-unit-ignores-host-ruleset"): ""
               else: "ExecReload=" & load & "\n"
  let table = when mutated("egress-unit-ignores-table"): ""
              else:
                if tableSha256.len > 0:
                  "X-Repro-Egress-Table-Sha256=" & tableSha256 & "\n"
                else: ""
  "[Unit]\n" &
  "Description=Reprobuild add-on: egress observer (its own nftables table)\n" &
  table &
  "Requires=" & AgentSlice & "\n" &
  "After=" & AgentSlice & "\n" &
  hostRuleset &
  "Before=" & AgentFetchUnit & " " & ReassertUnit & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "RemainAfterExit=yes\n" &
  "ExecStart=" & load & "\n" &
  reload &
  "ExecStop=-" & nft & " delete table inet repro_addon_egress\n" &
  "CapabilityBoundingSet=CAP_NET_ADMIN\n" &
  "AmbientCapabilities=\n" &
  "NoNewPrivileges=yes\n" &
  "ProtectSystem=strict\n" &
  "InaccessiblePaths=-/var/lib/repro -/run/repro\n" &
  "ProtectHome=yes\n" &
  "PrivateTmp=yes\n" &
  "PrivateDevices=yes\n" &
  "ProtectKernelTunables=yes\n" &
  "ProtectKernelModules=yes\n" &
  "ProtectKernelLogs=yes\n" &
  "ProtectControlGroups=yes\n" &
  "ProtectClock=yes\n" &
  "ProtectHostname=yes\n" &
  "RestrictNamespaces=yes\n" &
  "RestrictRealtime=yes\n" &
  "RestrictSUIDSGID=yes\n" &
  "LockPersonality=yes\n" &
  "SystemCallArchitectures=native\n" &
  EgressUnitsFloor &
  # It loads one root-written file with nft over netlink: no Unix socket
  # (§13 decision 181), no IP socket, nothing of the add-on's state.
  (when mutated("egress-units-unix-sockets"):
     "RestrictAddressFamilies=AF_NETLINK AF_UNIX\n"
   else: "RestrictAddressFamilies=AF_NETLINK\n") &
  "IPAddressDeny=any\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc egressCheckUnit*(reproExe: string): string =
  ## ``repro-addon-egress-check.service``: reads the table's counters and
  ## records every refused destination (DET-AO-3), and heartbeats. Started
  ## after every fetch, whatever its result, and by its timer.
  "[Unit]\n" &
  "Description=Reprobuild add-on: egress observer check (DET-AO-3)\n" &
  "After=" & EgressUnit & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "ExecStart=" & reproExe & " system addon egress-check\n" &
  # CAP_NET_ADMIN alone (§13 decision 188): its sink-form entries go into
  # the root drop directory under the evidence directory (EgressDropDir),
  # which the shipping unit's privileged first step moves into the
  # dynamic user's outbox; it never writes a directory another user owns.
  (when mutated("egress-check-dac-override"):
     "CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_OVERRIDE\n"
   else: "CapabilityBoundingSet=CAP_NET_ADMIN\n") &
  "AmbientCapabilities=\n" &
  "NoNewPrivileges=yes\n" &
  "ProtectSystem=strict\n" &
  (when mutated("egress-check-dac-override"):
     "ReadWritePaths=" & EvidenceDirPath & " -" & EvidenceShipStateDir & "\n"
   else: "ReadWritePaths=" & EvidenceDirPath & "\n") &
  # The sink write credential and the rest of EvidenceStateDir are hidden
  # too (A11 round 28): the check, uid 0 with the evidence directory
  # writable, reads none of it.
  (when mutated("egress-check-sees-credential"):
     "InaccessiblePaths=-/var/lib/repro/agent -/run/repro\n"
   else:
     "InaccessiblePaths=-/var/lib/repro/agent -/run/repro -" & EvidenceStateDir & "\n") &
  "ProtectHome=yes\n" &
  "PrivateTmp=yes\n" &
  "PrivateDevices=yes\n" &
  "ProtectKernelTunables=yes\n" &
  "ProtectKernelModules=yes\n" &
  "ProtectKernelLogs=yes\n" &
  "ProtectControlGroups=yes\n" &
  "ProtectClock=yes\n" &
  "ProtectHostname=yes\n" &
  "RestrictNamespaces=yes\n" &
  "RestrictRealtime=yes\n" &
  "RestrictSUIDSGID=yes\n" &
  "LockPersonality=yes\n" &
  "SystemCallArchitectures=native\n" &
  EgressUnitsFloor &
  # Falsifying build of the trace gate: the check's filter without the
  # netlink I/O it reads the counters with.
  (when mutated("egress-check-filter-without-network-io"):
     "SystemCallFilter=~@network-io\n"
   else: "") &
  # AF_NETLINK alone (§13 decision 181): it reads the table's counters
  # over netlink and needs no Unix socket, so neither the system bus nor
  # PID 1's private socket is reachable from it.
  (when mutated("egress-units-unix-sockets"):
     "RestrictAddressFamilies=AF_NETLINK AF_UNIX\n"
   else: "RestrictAddressFamilies=AF_NETLINK\n") &
  "IPAddressDeny=any\n"

proc egressCheckTimer*(heartbeatSec: int): string =
  "[Unit]\n" &
  "Description=Reprobuild add-on: egress observer heartbeat\n" &
  "\n" &
  "[Timer]\n" &
  "OnBootSec=1min\n" &
  "OnUnitActiveSec=" & $heartbeatSec & "s\n" &
  "Unit=" & EgressCheckUnit & "\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc observeFetchUnit*(content: string): string =
  ## The fetch unit under the egress observer: in its own slice, which the
  ## table matches; not run without the table; and every run, whatever its
  ## result, followed by the check that reads the table. A transformation of
  ## the unobserved unit, so bootstrap and ``evidence-enrol`` (which has only
  ## the unit as installed) render the same bytes.
  for line in content.splitLines(keepEol = true):
    if line.startsWith("After=network-online.target") and EgressUnit notin line:
      result.add(line.strip(leading = false) & " " & EgressUnit & "\n")
      result.add("Requires=" & EgressUnit & "\n")
    elif line == "OnSuccess=" & AgentApplyUnit & "\n":
      result.add("OnSuccess=" & AgentApplyUnit & " " & EgressCheckUnit & "\n")
      result.add("OnFailure=" & EgressCheckUnit & "\n")
    elif line.startsWith("ExecStart=") and "agent-fetch" in line:
      result.add(line)
      result.add("Slice=" & AgentSlice & "\n")
    else:
      result.add(line)

proc unobservedFetchUnit(reproExe: string; a: AgentUnitsInputs): string =
  ## ``repro-agent-fetch.service`` (spec §9.1): a dynamic user with no
  ## capabilities, a read-only system, no access to the add-on's state
  ## (the recipient key, the sequence floor), and egress to the pinned
  ## origin addresses only. Its one product is the staging directory;
  ## when it succeeds, systemd starts the apply unit. Its first step runs
  ## as root (``+``, none of the confinement below applies to it): the
  ## floor gate, whose verdict the fetch reads before it fetches anything
  ## (``agent_split.readFloorGate``).
  let egress =
    when mutated("agent-fetch-unrestricted-egress"): ""
    else:
      "IPAddressDeny=any\n" &
      (if a.allowedAddresses.len > 0:
         "IPAddressAllow=" & a.allowedAddresses.join(" ") & "\n" else: "")
  let hostsBind = if a.hosts.len > 0:
                    "BindReadOnlyPaths=" & AgentHostsPath & ":/etc/hosts\n"
                  else: ""
  # The compile links and runs the profile binary under the state
  # directory, which systemd mounts noexec for a dynamic user; the state
  # directory alone is made exec-capable again (systemd.exec(5) ExecPaths=).
  # The whole state directory, which exists before the unit's namespace is
  # set up (the compile directory below it may not yet); "-" tolerates a
  # spelling the host does not have.
  let compileExec = "ExecPaths=-/var/lib/private/" & AgentFetchStateName &
    " -/var/lib/" & AgentFetchStateName & "\n"
  let stateHidden = when mutated("agent-floor-in-fetch-state"): ""
                    else: "InaccessiblePaths=-/var/lib/repro\n"
  # The fetch unit needs no system bus either (resolved answers there too).
  let noResolver = when mutated("agent-dns-via-resolved"): ""
                   else: ResolverSocketsHidden &
                         "InaccessiblePaths=-/run/dbus -/var/run/dbus\n"
  "[Unit]\n" &
  "Description=Reprobuild add-on deploy agent: fetch (unprivileged)\n" &
  "After=network-online.target repro-store.mount\n" &
  "Wants=network-online.target\n" &
  "OnSuccess=" & AgentApplyUnit & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "ExecStartPre=+" & reproExe & " system addon agent-floor-gate\n" &
  "ExecStart=" & reproExe & " system addon agent-fetch\n" &
  "DynamicUser=yes\n" &
  "StateDirectory=" & AgentFetchStateName & "\n" &
  "TimeoutStartSec=30min\n" &
  # It compiles a source profile (when the manifest ships one).
  agentCompileBounds() &
  # The CONF-1 floor, whole: the unit that parses what the network brings.
  "CapabilityBoundingSet=\n" &
  "AmbientCapabilities=\n" &
  "NoNewPrivileges=yes\n" &
  "ProtectSystem=strict\n" &
  "ProtectHome=yes\n" &
  "PrivateTmp=yes\n" &
  "PrivateDevices=yes\n" &
  "ProtectKernelTunables=yes\n" &
  "ProtectKernelModules=yes\n" &
  "ProtectKernelLogs=yes\n" &
  "ProtectControlGroups=yes\n" &
  "ProtectClock=yes\n" &
  "ProtectHostname=yes\n" &
  "ProtectProc=invisible\n" &
  "RestrictNamespaces=yes\n" &
  "RestrictRealtime=yes\n" &
  "RestrictSUIDSGID=yes\n" &
  "LockPersonality=yes\n" &
  (when mutated("fetch-unit-without-mdwe"): ""
   else: "MemoryDenyWriteExecute=yes\n") &
  "SystemCallArchitectures=native\n" &
  FetchSyscallFilter &
  "SystemCallErrorNumber=EPERM\n" &
  # UMask= stays systemd's 0022: the outputs the fetch materialises keep
  # the modes the cache archive records only through it, and the archive
  # digest the manifest pins covers them (a 0077 umask made every staged
  # executable hash differently, measured on Debian 13). The staging area
  # is private anyway: the state directory of a dynamic user is 0700.
  "X-Repro-Floor-Unset=UMask: materialised outputs take the archive's " &
    "modes through it, and the pinned digest covers them; ProcSubset: the " &
    "profile compile and the C compiler read /proc/cpuinfo and /proc/meminfo\n" &
  "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX\n" &
  stateHidden & noResolver & compileExec & egress & hostsBind

proc agentPollSec*(a: AgentUnitsInputs): int =
  if a.pollIntervalSec > 0: a.pollIntervalSec else: DefaultAgentPollSec

proc agentFetchUnit*(reproExe: string; a: AgentUnitsInputs;
                     observed = false): string =
  ## ``repro-agent-fetch.service``; ``observed``: under the egress observer
  ## (``observeFetchUnit``). THE one renderer of the fetch unit: bootstrap,
  ## ``evidence-enrol``, ``agent-repin`` and the own-object migration all
  ## call it, with the inputs ``fetchUnitInputsOf`` reads back from an
  ## installed unit when they have no fresh ones (A11 review finding 2).
  let u = unobservedFetchUnit(reproExe, a)
  if observed: observeFetchUnit(u) else: u

proc fetchUnitInputsOf*(unit: string): AgentUnitsInputs =
  ## What an installed fetch unit was rendered from, as far as its bytes
  ## say: the allow-list, and whether it binds the agent's hosts file (its
  ## entries are in that file, not in the unit: one placeholder stands for
  ## them).
  for l in unit.splitLines():
    if l.startsWith("IPAddressAllow="):
      for a in l["IPAddressAllow=".len .. ^1].splitWhitespace():
        result.allowedAddresses.add(a)
    elif l.startsWith("BindReadOnlyPaths=" & AgentHostsPath & ":"):
      result.hosts = @[("0.0.0.0", "hosts-file")]

proc fetchUnitExe*(unit: string): string =
  ## The add-on binary an installed fetch unit runs.
  for l in unit.splitLines():
    if l.startsWith("ExecStart="):
      return l["ExecStart=".len .. ^1].splitWhitespace()[0]
  ""

proc agentFetchTimer*(a: AgentUnitsInputs = AgentUnitsInputs()): string =
  # The default renders as it always did (``5min``), so a host bootstrapped
  # without an interval keeps the bytes of its generation 0.
  let every = if a.pollIntervalSec <= 0: "5min" else: $a.pollIntervalSec & "s"
  "[Unit]\n" &
  "Description=Reprobuild add-on deploy agent: poll for desired state\n" &
  "\n" &
  "[Timer]\n" &
  "OnBootSec=2min\n" &
  "OnUnitActiveSec=" & every & "\n" &
  "RandomizedDelaySec=" & $AgentPollRandomDelaySec & "s\n" &
  "Unit=" & AgentFetchUnit & "\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

const AgentApplyMemoryMax* = "512M"
  ## The apply unit's ``MemoryMax=`` (spec §9.1): a ceiling that leaves room
  ## on the smallest supported host (a 1 GB Raspberry Pi 2) while bounding a
  ## runaway apply. Past it the kernel kills the apply inside its own
  ## control group and the tick fails, instead of pushing the host into
  ## swap or its global OOM killer. The staging copy and the closure-digest
  ## check stream in fixed-size chunks (``copyTreeFd``,
  ## ``prefixSubsetArchiveDigestHex``), and so does the ``.deb`` realiser
  ## (``apt_jammy``: ar(5) headers by offset, the data member copied in
  ## chunks), so none of them grows with the staged or archived bytes.
  ## ``LimitMEMLOCK=infinity`` locks plaintext secrets inside it too.

proc agentApplyUnit*(reproExe: string; homeReadOnly = false): string =
  ## ``repro-agent-apply.service`` (spec §9.1): root, but no network of
  ## any kind, a bounded capability set without ``CAP_NET_ADMIN``, and,
  ## because it opens sealed envelopes, plaintext locked in RAM and no
  ## swap (§10.3, decision 25). It reads the fetch unit's staging only
  ## through descriptors, into its own copy. ``homeReadOnly``: on an
  ## Omarchy base its plans compare the post-update hook in the account's
  ## home with the ledger, as the re-assert unit does (spec §4.3.2).
  let net = when mutated("agent-apply-has-network"): ""
            else: ResolverSocketsHidden
  "[Unit]\n" &
  "Description=Reprobuild add-on deploy agent: apply\n" &
  "After=repro-store.mount " & AgentFetchUnit & "\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "ExecStart=" & reproExe & " system addon agent-apply\n" &
  "TimeoutStartSec=3h\n" &
  privilegedConfinement(network = mutated("agent-apply-has-network"),
                        homeReadOnly = homeReadOnly) &
  "MemoryMax=" & AgentApplyMemoryMax & "\n" &
  net & NoSwapLine

proc evidenceHeartbeatSec*(e: EvidenceUnitsInputs): int =
  if e.heartbeatSec > 0: e.heartbeatSec else: DefaultEvidenceHeartbeatSec

proc sinkEndpoint*(e: EvidenceUnitsInputs): string =
  ## ``address:port``, IPv6 in brackets.
  (if ':' in e.sinkAddress: "[" & e.sinkAddress & "]" else: e.sinkAddress) &
    ":" & $e.sinkPort

proc renderEvidenceConf*(e: EvidenceUnitsInputs; agent: AgentUnitsInputs): string =
  ## ``/etc/repro/evidence.conf``: ``key = value`` lines, ``#`` comments.
  ## ``tick-interval`` is the longest a deploy agent's tick may take to
  ## follow the previous one (its timer plus the timer's random delay); 0
  ## when the host has no agent, so no tick is expected.
  let tick = if agent.target.len > 0:
               agentPollSec(agent) + AgentPollRandomDelaySec
             else: 0
  "# Reprobuild add-on: the Evidence sink this host ships its records to\n" &
  "# (spec §10.4) and the intervals the off-host silence check expects.\n" &
  "sink = " & sinkEndpoint(e) & "\n" &
  "sink-host = " & e.sinkHostId & "\n" &
  "heartbeat-interval = " & $evidenceHeartbeatSec(e) & "\n" &
  "tick-interval = " & $tick & "\n"

proc evidenceShipConfinement*(e: EvidenceUnitsInputs): seq[string] =
  ## The shipping unit's identity and sandbox, one ``Key=value`` per line
  ## (§13 decision 181): the unit file carries these lines, and the
  ## transient runs root callers start (``systemd-run -p``) carry the same
  ## ones, so there is one confinement for every decoder of the sink's
  ## bytes.
  ##
  ## - A dynamic user, never uid 0, with no capability; its own state
  ##   directory and outbox (``StateDirectory=``, chowned to it by systemd
  ##   at each start).
  ## - The sink write credential through ``LoadCredential=``: systemd
  ##   (root) reads it from the ``0700 root`` ``EvidenceStateDir`` and the
  ##   unit reads it from ``$CREDENTIALS_DIRECTORY``, readable by it alone.
  ## - ``/var/lib/repro`` and ``/run/repro`` hidden: nothing there is the
  ##   shipper's. ``/repro`` stays visible read-only (the unit's own binary
  ##   is in the store), as everything is under ``ProtectSystem=strict``.
  ## - ``RestrictAddressFamilies=AF_INET AF_INET6``: no ``AF_UNIX``
  ##   socket can be made, so neither the system bus nor PID 1's private
  ##   socket is reachable (its stdout and stderr are descriptors systemd
  ##   passes, not sockets it opens); IP egress to the sink's address only.
  let user = when mutated("evidence-ship-runs-as-root"): newSeq[string]()
             else: @["DynamicUser=yes", "User=" & EvidenceShipUser]
  let families = when mutated("evidence-ship-unix-sockets"):
                   "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX"
                 else: "RestrictAddressFamilies=AF_INET AF_INET6"
  let egress = when mutated("evidence-ship-unrestricted-egress"): newSeq[string]()
               else: @["IPAddressDeny=any", "IPAddressAllow=" & e.sinkAddress]
  let hidden = when mutated("evidence-ship-sees-agent-keys"): "-/run/repro"
               else: "-/var/lib/repro -/run/repro"
  result = user & @[
    "StateDirectory=repro-addon-evidence repro-addon-evidence/outbox",
    "StateDirectoryMode=0700",
    "LoadCredential=" & EvidenceCredentialNames[0] & ":" &
      EvidenceCredentialCertPath,
    "LoadCredential=" & EvidenceCredentialNames[1] & ":" &
      EvidenceCredentialKeyPath,
    "Environment=" & EvidenceShipConfinedEnv & "=1",
    "CapabilityBoundingSet=",
    "AmbientCapabilities=",
    "NoNewPrivileges=yes",
    "ProtectSystem=strict",
    "InaccessiblePaths=" & hidden,
    "ProtectHome=yes",
    "PrivateTmp=yes",
    "PrivateDevices=yes",
    "ProtectKernelTunables=yes",
    "ProtectKernelModules=yes",
    "ProtectKernelLogs=yes",
    "ProtectControlGroups=yes",
    "ProtectClock=yes",
    "ProtectHostname=yes",
    "ProtectProc=invisible",
    "RestrictNamespaces=yes",
    "RestrictRealtime=yes",
    "RestrictSUIDSGID=yes",
    "LockPersonality=yes",
    "MemoryDenyWriteExecute=yes",
    "SystemCallArchitectures=native"]
  for l in FetchSyscallFilter.splitLines():
    if l.len > 0: result.add(l)
  result.add("SystemCallErrorNumber=EPERM")
  result.add(families)
  for l in (ResolverSocketsHidden & "InaccessiblePaths=-/run/dbus -/var/run/dbus\n").splitLines():
    if l.len > 0: result.add(l)
  result.add(egress)

proc evidenceShipUnit*(reproExe: string; e: EvidenceUnitsInputs): string =
  ## ``repro-addon-evidence.service`` (spec §10.4): ships the outbox to the
  ## Evidence sink and heartbeats, as a dynamic user with no capability
  ## (``evidenceShipConfinement``; §13 decision 181). It is the only add-on
  ## unit that talks to the sink; the units that write records (apply,
  ## re-assert, the apt hook) have no network and cannot sign as the sink
  ## credential, and this one cannot sign attestations. The apt and ALPM
  ## hook wrappers' events are turned into records first, by a privileged
  ## ``ExecStartPre=+`` step that reads root's own logs and decodes nothing
  ## from the network.
  "[Unit]\n" &
  "Description=Reprobuild add-on: ship evidence records to the Evidence sink\n" &
  "After=network-online.target\n" &
  # Started once per record that lands, so a burst must never trip the
  # default start limit (5 in 10 s): that failed the path unit, for good
  # (A11 audit F2). The unit drains the whole outbox per run and does
  # nothing when it is empty, so it needs no rate limit.
  (when mutated("evidence-path-rate-limited"): "" else: "StartLimitIntervalSec=0\n") &
  "Wants=network-online.target\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "ExecStartPre=+" & reproExe & " system addon evidence-harvest\n" &
  "ExecStart=" & reproExe & " system addon evidence-ship\n" &
  "TimeoutStartSec=" & (when mutated("ship-backoff-reaches-timeout"): "300"
                         else: $EvidenceShipTimeoutStartSec) & "\n" &
  evidenceShipConfinement(e).join("\n") & "\n"

proc storeVerifyUnit*(reproExe: string): string =
  ## ``repro-addon-store-verify.service`` (spec §13 decision 46): the current
  ## generation's store paths against their realisation digests, in the
  ## background after boot -- started by its timer, wanted by nothing at
  ## boot, so it never holds the boot up -- at idle CPU and IO priority and
  ## within a time budget. The apply unit's confinement, with no network.
  "[Unit]\n" &
  "Description=Reprobuild add-on: verify the store against its realisation digests (DET-AO-5)\n" &
  "After=" & ReassertUnit & " repro-store.mount\n" &
  "\n" &
  "[Service]\n" &
  "Type=oneshot\n" &
  "ExecStart=" & reproExe & " system addon store-verify --background\n" &
  "Nice=19\n" &
  "IOSchedulingClass=idle\n" &
  "CPUSchedulingPolicy=idle\n" &
  "TimeoutStartSec=" & $(StoreVerifyBudgetSec + 300) & "\n" &
  privilegedConfinement(network = false)

proc storeVerifyTimer*(): string =
  "[Unit]\n" &
  "Description=Reprobuild add-on: store verification after boot and every 6 h\n" &
  "\n" &
  "[Timer]\n" &
  "OnBootSec=2min\n" &
  "OnUnitActiveSec=" & $StoreVerifyIntervalSec & "s\n" &
  "Unit=" & StoreVerifyUnit & "\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc evidenceShipPathUnit*(): string =
  ## Starts the shipping unit whenever a record lands in the outbox (DET-6:
  ## it leaves at once, not at the next timer). ``DirectoryNotEmpty=``, not
  ## ``PathChanged=``: systemd drops a ``PathChanged=`` event that arrives
  ## while the unit it starts is still active, so a record that landed
  ## during a shipping run waited for the timer (A11 drill D1). A
  ## ``DirectoryNotEmpty=`` condition is checked again whenever the shipping
  ## unit stops, so such a record starts the next run at once
  ## (systemd.path(5)). The shipping run waits before it exits while
  ## entries stay queued (the sink unreachable), which bounds how often the
  ## condition restarts it.
  "[Unit]\n" &
  "Description=Reprobuild add-on: ship each evidence record as it is written\n" &
  "\n" &
  "[Path]\n" &
  (when mutated("evidence-path-changed-only"):
     "PathChanged=" & EvidenceOutboxPath & "\n"
   else:
     "DirectoryNotEmpty=" & EvidenceOutboxPath & "\n") &
  # The egress check's drop directory too (§13 decision 188): an entry
  # there starts the shipping unit, whose privileged first step moves it
  # into the outbox.
  "DirectoryNotEmpty=" & EgressDropDir & "\n" &
  # And the outbox from before §13 decision 181: the engine units that keep
  # the bootstrap engine on a migrated host (store-verify, secrets, the apt
  # hook) write their records there for the host's life, and the harvest
  # moves them (A11 round 27). Without this they would wait for the timer.
  (when mutated("path-unit-ignores-legacy-outbox"): "" else:
     "DirectoryNotEmpty=" & LegacyOutboxPath & "\n") &
  # No trigger limit either: a path unit that hits one fails and stays
  # failed (A11 audit F2).
  (when mutated("evidence-path-rate-limited"): "" else:
     "TriggerLimitIntervalSec=0\n") &
  # No MakeDirectory=: the outbox is the shipping unit's dynamic user's
  # (StateDirectory=), and PID 1 would make it by path, as root, in a
  # directory that user owns (§13 decision 181).
  "Unit=" & EvidenceShipUnit & "\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc evidenceShipTimer*(e: EvidenceUnitsInputs): string =
  ## The shipping unit's heartbeat (DET-5) and its retry while the sink is
  ## unreachable.
  "[Unit]\n" &
  "Description=Reprobuild add-on: evidence heartbeat\n" &
  "\n" &
  "[Timer]\n" &
  "OnBootSec=1min\n" &
  "OnUnitActiveSec=" & $evidenceHeartbeatSec(e) & "s\n" &
  "Unit=" & EvidenceShipUnit & "\n" &
  "\n" &
  "[Install]\n" &
  "WantedBy=repro-addon.target\n"

proc profileD(reproExe: string): string =
  let bindir = reproExe[0 ..< reproExe.rfind('/')]
  "# Reprobuild add-on: put the add-on's repro on PATH.\n" &
  "case \":$PATH:\" in\n" &
  "  *\":" & bindir & ":\"*) ;;\n" &
  "  *) PATH=\"$PATH:" & bindir & "\" ;;\n" &
  "esac\n"

proc isPublicKeyHex*(s: string): bool =
  ## A 65-byte uncompressed ECDSA-P256 public key in lower- or upper-case
  ## hex (the anchor-file and ``caches.conf`` spelling).
  s.len == 130 and s[0 .. 1] == "04" and s.allCharsInSet(HexDigits)

proc parseAnchorKeys*(text, what: string): seq[string] =
  ## The keys of an anchor file (one hex key per line, ``#`` comments),
  ## lower-cased, de-duplicated and sorted, so the same set always renders
  ## to the same bytes. A malformed line raises.
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    if not isPublicKeyHex(line):
      raise newException(ValueError, what & ": not an uncompressed P-256 " &
        "public key in hex: " & line)
    let k = line.toLowerAscii()
    if k notin result: result.add(k)
  result.sort()

proc renderAnchors*(keys: seq[string]): string =
  ## The deploy-signer anchor file, in the format the deploy agent's
  ## ``--allowed-signers`` reads (``repro_peer_cache/auth.loadTrustAnchors``).
  result = "# Reprobuild add-on: deploy-manifest signers this host accepts.\n"
  for k in keys: result.add(k & "\n")

proc renderCachesConf*(url: string; keys: seq[string]): string =
  ## ``/etc/repro/caches.conf`` holding exactly one cache, trusted for
  ## exactly the publisher anchors given at bootstrap. With no cache, the
  ## file lists none, and the default-untrusted client substitutes nothing.
  ## A cache without a key would be one nothing may be substituted from, so
  ## it is refused rather than written.
  result = "# Reprobuild add-on: the binary cache this host substitutes from,\n" &
           "# and the only producer keys trusted for it (default-untrusted).\n"
  if url.len == 0:
    if keys.len > 0:
      raise newException(ValueError, "cache publisher anchors were given " &
        "without a cache URL")
    result.add("# No cache is configured: nothing is substituted.\n")
    return
  if keys.len == 0:
    raise newException(ValueError, "a cache URL was given without publisher " &
      "anchors; under default-untrusted it could never be used")
  if not (url.startsWith("https://") or url.startsWith("http://")) or
      url.find({' ', '"', '\n', '\r', '\t'}) >= 0:
    raise newException(ValueError, "invalid cache URL: " & url)
  result.add("[addon]\n")
  result.add("url = \"" & url & "\"\n")
  result.add("trusted-public-keys = \"" & keys.join(", ") & "\"\n")

proc egressObjects*(inp: Gen0Inputs): seq[OwnObject] =
  ## The egress observer's objects, in apply order (the slice before the
  ## unit that requires it, the table's unit before the check).
  @[OwnObject(kind: ookEtcFile, path: EgressNftPath,
              content: renderEgressNft(inp.egress.allowedAddresses)),
    OwnObject(kind: ookUnit, unit: AgentSlice, path: unitPath(AgentSlice),
              content: agentSliceUnit(), enabled: true),
    OwnObject(kind: ookUnit, unit: EgressUnit, path: unitPath(EgressUnit),
              content: egressUnit(inp.egress.nft,
                sha256Hex(renderEgressNft(inp.egress.allowedAddresses))),
              enabled: true),
    OwnObject(kind: ookUnit, unit: EgressCheckUnit,
              path: unitPath(EgressCheckUnit),
              content: egressCheckUnit(inp.reproExe), enabled: false),
    OwnObject(kind: ookUnit, unit: EgressCheckTimer,
              path: unitPath(EgressCheckTimer),
              content: egressCheckTimer(evidenceHeartbeatSec(inp.evidence)),
              enabled: true)]

proc evidenceObjects*(inp: Gen0Inputs): seq[OwnObject]
  ## Below.

proc agentObjects*(inp: Gen0Inputs;
                   homeReadOnly = inp.omarchyHome.len > 0): seq[OwnObject] =
  ## The deploy agent's objects (A8), in apply order: ``agent.conf``, its
  ## hosts file, the apply unit, the egress observer when ``inp.egress``
  ## names an ``nft``, the fetch unit and its timer. Bootstrap's and
  ## ``agent-enrol``'s (§13 decision 210), from one renderer.
  ## ``homeReadOnly``: an Omarchy base's apply unit reads the home (AR6);
  ## ``agent-enrol``, which has no preflight, reads it from generation 0's
  ## re-assert unit.
  result.add(OwnObject(kind: ookEtcFile, path: AgentConfPath,
                       content: renderAgentConf(inp.agent)))
  if inp.agent.hosts.len > 0:
    result.add(OwnObject(kind: ookEtcFile, path: AgentHostsPath,
                         content: renderAgentHosts(inp.agent)))
  result.add(OwnObject(kind: ookUnit, unit: AgentApplyUnit,
    path: unitPath(AgentApplyUnit), content: agentApplyUnit(inp.reproExe,
      homeReadOnly = homeReadOnly),
    enabled: false))
  let observed = inp.egress.nft.len > 0
  if observed:
    result.add(egressObjects(inp))
  result.add(OwnObject(kind: ookUnit, unit: AgentFetchUnit,
    path: unitPath(AgentFetchUnit),
    content: agentFetchUnit(inp.reproExe, inp.agent, observed),
    enabled: false))
  result.add(OwnObject(kind: ookUnit, unit: AgentFetchTimer,
    path: unitPath(AgentFetchTimer), content: agentFetchTimer(inp.agent),
    enabled: true))

proc generation0Objects*(inp: Gen0Inputs): seq[OwnObject] =
  ## The add-on's own objects, in apply order: the target first (the other
  ## units are wanted by it), the mount before the unit that is ordered
  ## after it.
  if inp.reproExe.len == 0 or not inp.reproExe.startsWith(StoreRoot & "/"):
    raise newException(ValueError,
      "generation 0 needs the add-on's repro inside " & StoreRoot &
      ", got '" & inp.reproExe & "'")
  result = @[
    OwnObject(kind: ookEtcFile, path: DeploySignersPath,
              content: renderAnchors(inp.deploySigners)),
    OwnObject(kind: ookEtcFile, path: CachesConfPath,
              content: renderCachesConf(inp.cacheUrl, inp.cachePublishers)),
    OwnObject(kind: ookUnit, unit: AddonTarget, path: unitPath(AddonTarget),
              content: targetUnit(), enabled: true)]
  if inp.reproSubvolume.what.len > 0:
    result.add(OwnObject(kind: ookUnit, unit: ReproMountUnit,
                         path: unitPath(ReproMountUnit),
                         content: reproMountUnit(inp.reproSubvolume),
                         enabled: true))
  result.add @[
    OwnObject(kind: ookUnit, unit: StoreMountUnit,
              path: unitPath(StoreMountUnit), content: storeMountUnit(),
              enabled: true),
    OwnObject(kind: ookUnit, unit: SecretsUnit, path: unitPath(SecretsUnit),
              content: secretsUnit(inp.reproExe), enabled: true),
    OwnObject(kind: ookUnit, unit: ReassertUnit, path: unitPath(ReassertUnit),
              content: reassertUnit(inp.reproExe,
                homeReadOnly = inp.omarchyHome.len > 0), enabled: true),
    OwnObject(kind: ookUnit, unit: BootHoldUnit, path: unitPath(BootHoldUnit),
              content: bootHoldUnit(), enabled: true),
    OwnObject(kind: ookUnit, unit: BootConfirmUnit, path: unitPath(BootConfirmUnit),
              content: bootConfirmUnit(inp.reproExe,
                homeReadOnly = inp.omarchyHome.len > 0), enabled: true),
  ]
  case inp.packageManagerHook
  of pmhApt:
    result.add(OwnObject(kind: ookEtcFile, path: AptHookPath,
                         content: aptHook(inp.reproExe)))
  of pmhAlpm:
    result.add(OwnObject(kind: ookEtcFile, path: AlpmHookPath,
                         content: alpmHook(inp.reproExe)))
  of pmhNone:
    discard
  result.add(OwnObject(kind: ookEtcFile, path: ProfileDPath,
                       content: profileD(inp.reproExe)))
  if inp.agent.target.len > 0:
    # The deploy agent's units (A8): present only on a host bootstrapped
    # with a target and manifest sources, so a host without them keeps the
    # generation 0 it had.
    result.add(agentObjects(inp))
  if inp.evidence.sinkAddress.len > 0:
    # The Evidence sink (A11): present only on a host bootstrapped with
    # one, so a host without it keeps the generation 0 it had.
    result.add(evidenceObjects(inp))

proc evidenceObjects*(inp: Gen0Inputs): seq[OwnObject] =
  ## Generation 0's evidence objects (the sink's configuration and CA, the
  ## shipping unit, its path unit and timer).
  if true:
    result.add(OwnObject(kind: ookEtcFile, path: EvidenceConfPath,
                         content: renderEvidenceConf(inp.evidence, inp.agent)))
    result.add(OwnObject(kind: ookEtcFile, path: EvidenceSinkCaPath,
                         content: inp.evidence.sinkCaPem))
    result.add(OwnObject(kind: ookUnit, unit: EvidenceShipUnit,
      path: unitPath(EvidenceShipUnit),
      content: evidenceShipUnit(inp.reproExe, inp.evidence), enabled: false))
    result.add(OwnObject(kind: ookUnit, unit: EvidenceShipPathUnit,
      path: unitPath(EvidenceShipPathUnit), content: evidenceShipPathUnit(),
      enabled: true))
    result.add(OwnObject(kind: ookUnit, unit: EvidenceShipTimer,
      path: unitPath(EvidenceShipTimer),
      content: evidenceShipTimer(inp.evidence), enabled: true))
    result.add(OwnObject(kind: ookUnit, unit: StoreVerifyUnit,
      path: unitPath(StoreVerifyUnit), content: storeVerifyUnit(inp.reproExe),
      enabled: false))
    result.add(OwnObject(kind: ookUnit, unit: StoreVerifyTimer,
      path: unitPath(StoreVerifyTimer), content: storeVerifyTimer(),
      enabled: true))

proc contentFileName*(o: OwnObject): string =
  ## The file under the generation's files prefix that holds ``o``'s body.
  sha256Hex(o.content)

proc renderOwnProfile*(objects: seq[OwnObject]; filesDir: string): string =
  ## Canonical system-profile text for the add-on's own objects. File
  ## bodies are read from ``filesDir/<sha256>``.
  for o in objects:
    case o.kind
    of ookEtcFile:
      result.add("fs.systemFile {\n")
      result.add("  path = \"" & o.path & "\"\n")
      result.add("  sourceLocal = \"" & filesDir & "/" & contentFileName(o) &
                 "\"\n")
      result.add("}\n\n")
    of ookUnit:
      assertInlineSafe("unit " & o.unit, o.content)
      result.add("systemd.systemUnit {\n")
      result.add("  name = \"" & o.unit & "\"\n")
      result.add("  content = \"" & o.content & "\"\n")
      result.add("  enabled = " & (if o.enabled: "true" else: "false") & "\n")
      result.add("}\n\n")

proc ownObjectPaths*(objects: seq[OwnObject]): seq[string] =
  ## Every path generation 0 writes, sorted: the preflight requires all of
  ## them to be absent.
  for o in objects:
    result.add(o.path)
  result.sort()

proc installTargets*(unitContent: string): seq[tuple[kind, target: string]] =
  ## Every ``[Install]`` directive of a unit (systemd.unit(5) "[Install]
  ## Section Options", systemd 252-260): ``WantedBy`` / ``RequiredBy`` /
  ## ``UpheldBy`` (a symlink in ``<target>.wants`` / ``.requires`` /
  ## ``.upholds``), ``Alias`` (a symlink with the alias name), and the two
  ## that make ``systemctl enable`` do more than link this unit: ``Also``
  ## (enable those units too) and ``DefaultInstance`` (the instance a
  ## template is enabled as). Space-separated lists are split; the caller
  ## decides what each kind may do.
  when mutated("install-targets-ignore-alias-also"):
    const known = ["WantedBy", "RequiredBy"]
  else:
    const known = ["WantedBy", "RequiredBy", "UpheldBy", "Alias", "Also",
                   "DefaultInstance"]
  var inInstall = false
  for raw in unitContent.splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      inInstall = line == "[Install]"
      continue
    if not inInstall or line.len == 0 or line[0] in {'#', ';'}:
      continue
    let eq = line.find('=')
    if eq < 0: continue
    let key = line[0 ..< eq].strip()
    if key in known:
      for v in line[eq + 1 .. ^1].splitWhitespace():
        result.add((kind: key, target: v))

proc hasInstallSection*(unitContent: string): bool =
  for raw in unitContent.splitLines():
    if raw.strip() == "[Install]": return true
  false

proc mountWhere*(unitContent: string): string =
  ## ``Where=`` of a ``.mount`` unit, "" if none.
  var inMount = false
  for raw in unitContent.splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      inMount = line == "[Mount]"
      continue
    if inMount and line.startsWith("Where="):
      return line["Where=".len .. ^1].strip()
  ""
