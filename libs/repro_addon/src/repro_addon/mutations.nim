## Compile-time falsifying mutations for the add-on's acceptance gates.
##
## Each do-no-harm gate of the add-on must be shown to fail when the
## property it checks is broken (a falsifying mutation or negative
## control, recorded red and then green). The breakage is compiled into a
## SEPARATE build of the add-on binary, selected with
## ``-d:reproAddonMutation=<name>``; a build without the define contains
## none of this code. Keeping the mutation out of the product binary means
## no runtime switch, environment variable or flag can ever turn one on in
## a real deployment, and the mutated binary has a different SHA-256, so it
## can never be mistaken for the published artefact.
##
## ``scripts/build_addon_static.sh --mutation <name>`` builds one; the gates
## take ``REPRO_ADDON_MUTATION=<name>`` to select which build they run, and
## invert their expectation (the gate must go red).
##
## =========================================  ==============================
## name                                       what the build does wrong
## =========================================  ==============================
## ``uninstall-skips-diversion-removal``      uninstall leaves every dpkg
##                                            diversion in place
## ``bootstrap-installs-jq``                  bootstrap also runs
##                                            ``apt-get install -y jq tree``
##                                            (``tree`` so the mutation
##                                            changes a base that already
##                                            ships ``jq``, as Ubuntu does)
## ``preflight-writes``                       the preflight writes a marker
##                                            file under ``/var/lib`` and
##                                            swallows a write error, so
##                                            only observing the write can
##                                            catch it
## ``apply-skips-kind-check``                 the apply does not refuse a
##                                            resource kind the add-on
##                                            does not manage before
##                                            applying it
## ``uninstall-discards-state-on-drift``      uninstall removes the state
##                                            directory and ledger even
##                                            when it left drift behind
## ``uninstall-discards-state-after-failed-store-removal``
##                                            uninstall removes the state
##                                            even when the store's own
##                                            removal failed
## ``recipient-key-0644``                     bootstrap writes the recipient
##                                            key group- and world-readable
## ``provisions-publisher-key``               bootstrap also leaves a binary
##                                            cache publisher keypair
## ``image-omits-gen0-ledger``                the image assembly (A16)
##                                            deletes the add-on's ledger
##                                            copy before power-off
## ``image-omits-store-closure``              the image assembly deletes
##                                            every apt closure's store
##                                            prefix before power-off
## ``image-bakes-recipient-key``              the image assembly creates the
##                                            recipient key in the image
## ``image-keeps-first-boot-state``           the image assembly's clean-up
##                                            keeps the assembly boot's
##                                            machine id and SSH host keys
## ``anywhere-digest-omits-profile``         `repro anywhere`'s plan digest
##                                            does not cover the profile
##                                            text it applies (an ENGINE
##                                            mutation: build with
##                                            REPRO_ADDON_MUTATION set)
## ``anywhere-probe-leaves-files``           `repro anywhere`'s clean-up
##                                            leaves a file in /var/tmp,
##                                            /root and /var/lib (an ENGINE
##                                            mutation: build with
##                                            REPRO_ADDON_MUTATION set)
## ``image-keeps-random-seed``               the image assembly's clean-up
##                                            leaves systemd-random-seed
##                                            running, so power-off writes
##                                            the assembly's seed
## ``observer-never-package-owned``           the collision observer reports
##                                            no package provenance: no
##                                            path is package-owned and no
##                                            unit is provided by a package
## ``observer-checks-path-text-only``         the collision observer never
##                                            ``lstat``s the components of
##                                            a target path (a link on it
##                                            goes unnoticed)
## ``exclusive-as-plain-restart``             an ``exclusive`` unit is
##                                            restarted like any other
##                                            (new instance started, then
##                                            the old one stopped) instead
##                                            of stopped and confirmed
##                                            before the switch
## ``sysctl-in-apply-namespace``              sysctl fragments are applied
##                                            by running systemd-sysctl in
##                                            the apply's own namespaces
##                                            instead of as a transient
##                                            unit in the host's
## ``exclusive-exited-by-top-level-procs``    an exclusive unit counts as
##                                            exited when the top-level
##                                            ``cgroup.procs`` of its group
##                                            is empty, and an unreadable
##                                            group as exited (a delegated
##                                            child group goes unseen)
## ``plan-id-omits-unit-state``               the add-on plan id covers the
##                                            units but not their observed
##                                            state, so a pinned apply does
##                                            not see a unit that crashed
##                                            since the plan
## ``partof-not-propagated``                  the plan leaves the stops and
##                                            restarts systemd carries along
##                                            ``PartOf=``/``BindsTo=``
##                                            implicit (no confirmed
##                                            stop-start of a dependent)
## ``trigger-not-paused``                     a stop-start unit's active
##                                            sockets/timers/paths are not
##                                            paused across the switch
## ``idle-unit-triggers-left-paused``         the triggers of a stop-start
##                                            unit that ended before step 2
##                                            are not started again
## ``removed-exclusive-stop-unconfirmed``     a removed exclusive unit is
##                                            stopped without confirming
##                                            its control group is empty
## ``unmanaged-predecessor-not-refused``      an unmanaged predecessor that
##                                            runs, is enabled or can be
##                                            triggered does not refuse the
##                                            plan, and no predecessor's
##                                            group is confirmed empty
##                                            before a start
## ``exclusive-planned-by-active-state``      exclusive units are planned by
##                                            ``ActiveState`` alone and no
##                                            group is confirmed empty before
##                                            a start (the pre-round-2 rule)
## ``reassert-required-by-boot``              the re-assert unit is wanted
##                                            by multi-user.target and
##                                            ``Requires=`` the store
##                                            mount, so a missing store
##                                            fails it before it reports
## ``reassert-skips-recovery``                the re-assert unit leaves an
##                                            interrupted switch as it
##                                            finds it (a negative control
##                                            of the hard-reset gate: the
##                                            resets must leave mixtures)
## ``addon-target-in-boot-order``             ``repro-addon.target`` keeps its
##                                            default dependencies, so
##                                            multi-user.target waits for
##                                            it and for the recovery
##                                            ordered before it
## ``current-remove-then-create``             the commit removes `current`
##                                            before creating the new link
##                                            (``repro_infra/state_dir``)
## ``nofollow-write-skips-fsync``             the no-follow writer neither
##                                            fsyncs the file it writes nor
##                                            its directory
##                                            (``repro_elevation``)
## ``refused-recovery-forgets-marker``        a refusal (an exclusive unit
##                                            that will not stop) inside a
##                                            replay or a revert is undone
##                                            like a fresh switch's: the
##                                            pending marker and plan are
##                                            removed while the host is
##                                            half-switched
## ``secrets-after-recovery``                 the boot secrets unit is
##                                            ordered after the boot
##                                            recovery
##                                            (``repro-addon-reassert``),
##                                            so every unit that loads
##                                            credentials -- ordered after
##                                            it -- and multi-user.target
##                                            wait for the recovery again
##                                            (the ordering A7 first
##                                            shipped)
## ``path-based-write-follows-links``         the drivers write managed
##                                            files with a path-based
##                                            ``open``, following any link
##                                            on the path
## ``scope-accepts-unnormalised-paths``       a target path or managed
##                                            prefix with a ``//``, ``.``
##                                            or ``..`` segment is not
##                                            refused (the parser's and
##                                            the scope check's canonical
##                                            form check is compiled out)
## ``pause-before-write``                     NOT a breakage: the test seam
##                                            of the write-time re-check
##                                            gate. The apply pauses after
##                                            planning, before the first
##                                            write, while the FIFO
##                                            ``/run/repro-addon-test-seam/
##                                            continue`` exists, so the
##                                            gate can change the host
##                                            deterministically in between
## ``pause-before-write-no-recheck``          the same seam, and the
##                                            write-time re-check (the
##                                            ``PreWriteGuard``, destroys
##                                            included) is not installed
## ``install-targets-ignore-alias-also``      a unit's ``[Install]`` is read
##                                            for ``WantedBy`` and
##                                            ``RequiredBy`` only: an
##                                            ``Alias``, ``Also`` or
##                                            ``UpheldBy`` is neither
##                                            decided nor ledgered
## ``kept-units-still-stopped``              (with the pause seam) a
##                                            removed unit step 2's
##                                            re-check keeps in place is
##                                            still stopped with the plan's
##                                            transitions
## ``apply-prints-reviewed-plan``            (with the pause seam) the
##                                            apply prints the reviewed
##                                            plan's transition list, not
##                                            the one steps 2 and 7 ran
##                                            after the re-check kept a
##                                            removed unit
## ``upholder-not-planned``                   the planner ignores
##                                            ``UpheldBy=``: an active
##                                            upholder is neither paused
##                                            around the unit, nor the
##                                            unit's own uphold link
##                                            removed first, nor refused
## ``secrets-on-disk``                        secrets are materialised under
##                                            ``/var/lib/repro/secrets`` (the
##                                            root filesystem) and the tmpfs
##                                            check is off
## ``secrets-on-tmpfs``                       a plain directory on /run's
##                                            tmpfs is accepted for the
##                                            secrets (no ramfs: its pages
##                                            can be swapped)
## ``secrets-single-retained-envelope``       a deploy agent's sealed
##                                            section replaces the one
##                                            retained envelope before its
##                                            apply, and every generation
##                                            materialises from it
## ``credentials-not-planned``                a credential change plans no
##                                            restart or stop-start
## ``rotation-not-reconciled``                a rotation cut short after its
##                                            rename is never completed
## ``secrets-plaintext-swappable``            plaintext buffers are not
##                                            locked in RAM and the
##                                            processes and units that hold
##                                            them run without
##                                            MemorySwapMax=0
## ``secrets-plaintext-unlocked``             plaintext buffers are not
##                                            locked in RAM (MemorySwapMax=0
##                                            is kept)
## ``replay-reverts-on-secrets``              a recovery replay whose
##                                            secrets cannot be
##                                            materialised reverts the
##                                            switch instead of finishing it
## ``retirement-not-resumed``                 a key retirement interrupted
##                                            between overwrite and rename
##                                            is never finished
## ``recipient-key-mode-unchecked``           the recipient key is used
##                                            whatever its owner and mode
## ``secrets-write-then-narrow``              a secret file is written by
##                                            path (following a link at its
##                                            temporary name) with the
##                                            umask's mode, then narrowed
## ``rotation-keeps-old-key``                 a rotation keeps the retired
##                                            recipient key and still opens
##                                            what is sealed to it (the
##                                            rotation gate's negative
##                                            control)
## ``apt-hook-without-timeout``               the apt hook runs the
##                                            verification with no
##                                            deadline, so a hung one
##                                            stalls dpkg
## ``apt-hook-without-exit0``                 the apt hook exits with the
##                                            verification's status, so a
##                                            failing or timed-out one
##                                            fails apt
## ``base-coupling-unflagged``                no unit is ever flagged
##                                            base-coupled
## ``base-matrix-unchecked``                  an apply against a base
##                                            outside the supported matrix
##                                            is not refused
## ``package-owner-absorbed``                 a ledger path a package came to
##                                            own is decided as the ledger's
##                                            (the pre-round-2 behaviour:
##                                            the plan absorbs the package's
##                                            ownership)
## ``hook-ignores-vendor-units``              the apt hook does not compare
##                                            vendor units with the
##                                            generation's record
## ``alpm-hook-without-timeout``              the ALPM hook runs the
##                                            verification with no
##                                            deadline, so a hung one
##                                            stalls pacman (AR6)
## ``alpm-hook-without-exit0``                the ALPM hook exits with the
##                                            verification's status
## ``alpm-hook-ignores-pacnew``               the pacman verification does
##                                            not report a ``.pacnew`` or
##                                            ``.pacsave`` beside a ledger
##                                            path
## ``harvest-apt-hook-only``                  the deploy agent's event-log
##                                            cursor and the evidence
##                                            harvest read only the apt
##                                            hook's log, never the ALPM
##                                            hook's (spec §7.8; AR7)
## ``omarchy-hook-without-timeout``           the Omarchy hook's root side
##                                            runs the verification with no
##                                            deadline
## ``omarchy-hook-no-unprivileged-record``    the Omarchy hook records
##                                            nothing when ``sudo -n``
##                                            fails
## ``omarchy-hook-writer-follows-links``      the Omarchy hook is written
##                                            by path, following links,
##                                            without the owner checks
## ``omarchy-hook-remover-follows-links``     uninstall removes the
##                                            Omarchy hook by path,
##                                            following links
## ``omarchy-hook-preflight-skips-walk``      the preflight passes the
##                                            Omarchy hook's path without
##                                            walking it
## ``omarchy-link-not-converted``             an apply on Omarchy leaves the
##                                            add-on's own link of an
##                                            earlier generation a link
## ``conversion-skips-recheck``               the link-to-copy conversion
##                                            writes over a leaf changed
##                                            since the plan
## ``conversion-refusal-unrecorded``          a refused link-to-copy
##                                            conversion does not record
##                                            the leaf it left as found,
##                                            so its revert refuses it
##                                            (spec §7.5)
## ``conversion-refusal-commits``             a refused link-to-copy
##                                            conversion does not withhold
##                                            the commit (spec §13
##                                            decisions 23, 189)
## ``pacnew-not-held``                         an apply rewrites a ledger
##                                            path with an unresolved
##                                            ``.pacnew`` or ``.pacsave``
##                                            beside it (spec §7.8, T47)
## ``omarchy-objects-link-form``              an Omarchy base gets
##                                            link-form objects (spec
##                                            §4.3.2, decision 189)
## ``debian-objects-link-form``              Debian and Ubuntu get
##                                            link-form objects (§13
##                                            decision 206)
## ``arch-objects-copy-form``                plain Arch gets copy-form
##                                            objects (the link form is
##                                            plain Arch's, §7.2)
## ``recovery-skips-stubborn-instance``      a replay or revert plans no
##                                            transition for an unchanged
##                                            exclusive unit it starts
##                                            again whose group is still
##                                            populated, and commits past
##                                            the instance (§7.2, §7.3)
## ``installed-copies-refused``              the floor refuses an
##                                            ``EnvironmentFile=`` the
##                                            generation installs as a copy
##                                            (§13 decisions 50 and 206)
## ``installed-copies-unverified``           the floor accepts an
##                                            ``EnvironmentFile=`` the
##                                            generation installed as a
##                                            copy whatever its bytes now
## ``conversion-done-ignores-attributes``    a regular file with the
##                                            copy's bytes counts as the
##                                            add-on's converted copy
##                                            whatever its owner and mode
## ``guard-events-unlogged``                 the network guard leaves no
##                                            ``addon.network-guard``
##                                            record in the generation log
##                                            (spec §4.5, §12.5 condition 4)
## ``omarchy-override-not-rechecked``         the verification after an
##                                            Omarchy update does not
##                                            re-check ``overrideBaseLayer``
##                                            acknowledgements
## ``apt-closure-unrecorded``                 the apt closure realiser
##                                            renames its prefixes into the
##                                            store with no receipt or index
##                                            row (``apt_closure.nim``)
## ``apt-deb-reader-follows-symlinks``        the realiser's ``data.tar``
##                                            reader writes through a
##                                            symlink the archive planted,
##                                            and the union builder's link
##                                            check is off
## ``closure-prefixes-unrooted``              the switch does not attach its
##                                            units' apt closure prefixes to
##                                            the pending root, so the
##                                            committed generation's root
##                                            does not hold them and
##                                            ``repro store gc`` collects a
##                                            closure a current unit binds
##                                            (G38)
## ``apt-deb-reader-reads-whole-file``       the ``.deb`` reader
##                                            (``apt_jammy``) loads the whole
##                                            archive into memory
## ``floor-ignored``                          a failure after the flip reverts
##                                            even below the signed rollback
##                                            floor
## ``agent-apply-skips-recheck``              the agent's apply unit takes the
##                                            fetch unit's compiled profile
##                                            without its own re-check
## ``agent-allows-management-path``           an agent apply may carry an sshd
##                                            drop-in, firewall or network
##                                            resource
## ``agent-apply-has-network``                the apply unit has no
##                                            ``PrivateNetwork=`` /
##                                            ``IPAddressDeny=``
## ``agent-fetch-unrestricted-egress``        the fetch unit has no
##                                            ``IPAddressAllow=`` /
##                                            ``IPAddressDeny=`` pair
## ``agent-floor-in-fetch-state``             the sequence floor lives in the
##                                            fetch unit's state directory
## ``agent-fetch-ignores-floor-gate``         the fetch unit fetches and
##                                            decodes a manifest whatever
##                                            root's floor gate says
## ``agent-compiles-in-apply``                the apply unit compiles a source
##                                            profile itself, as root
## ``agent-rereads-staging``                  the apply unit re-reads the
##                                            staging path after verifying
## ``agent-substitutes-untrusted``            the fetch unit substitutes with
##                                            trust enforcement off
## ``agent-extract-follows-links``            the fetch unit's archive
##                                            extraction writes through a
##                                            symlink component
## ``agent-install-copies-undeclared``       the apply unit copies every
##                                            staged entry, not only the
##                                            declared outputs
## ``agent-install-trusts-cwd``               a compiled action's ``cwd``
##                                            is checked by string prefix
## ``agent-dns-via-resolved``                 the fetch unit can reach
##                                            systemd-resolved / D-Bus
## ``agent-management-path-names-only``       ssh/firewall/network units
##                                            are matched by name only,
##                                            aliases not resolved
## ``agent-management-path-ignores-unit-names`` the management-path
##                                            refusal does not ask systemd
##                                            for a unit's ``Id``/``Names``
## ``agent-management-path-ignores-install-alias`` the refusal ignores the
##                                            ``Alias=`` a unit's own
##                                            ``[Install]`` would create
## ``agent-management-path-ignores-templates`` an instance (``ssh@x``) is
##                                            not matched by its template
## ``agent-staging-open-blocks``              the staging copy opens a file
##                                            without ``O_NONBLOCK`` or a
##                                            type re-check after the open
## ``agent-staging-reads-whole-file``         the staging copy reads each
##                                            file into memory before
##                                            writing it
## ``floor-only-on-confirm``                  the rollback floor bounds only
##                                            confirmation failures
## ``retargeted-address-accepted``           a resource whose address now
##                                            names another unit or path is
##                                            applied, leaving the old one
##                                            running and unledgered (A12)
## ``activity-edges-unselected``             an activity's store-package
##                                            edges are realised on every
##                                            host, selected or not (A12)
## ``addon-unit-renders-differently``         every unit the add-on writes
##                                            gains one comment line, so
##                                            its bytes differ from the
##                                            full realisation's (A12)
## ``confirm-overruns-deadline``              the confirm step keeps
##                                            probing for twice
##                                            ``confirmTimeout`` before it
##                                            gives up, so a failing or
##                                            hanging check holds the
##                                            switch past its deadline
## ``cross-prefix-glibc-unchecked``           preflight accepts a profile
##                                            compiler cross-built against a
##                                            newer glibc than the host's
##                                            (§7.9, the glibc exception)
## ``profile-cc-unresolved-unrefused``        a profile compile that resolves
##                                            no C compiler is handed to Nim
##                                            instead of refused (decision 31)
## ``apt-closure-adopts-unverified``          a realiser-v2 closure prefix is
##                                            adopted without verifying its
##                                            v2 hash or identity
## ``agent-management-path-ignores-dropin-prefixes``  a drop-in is judged by
##                                            its own unit name only, not by
##                                            the units systemd applies it to
##                                            (dash prefixes, template, type)
## ``agent-management-path-dropin-ignores-instance-forms``  a drop-in's
##                                            dash prefixes are taken from
##                                            the template only, so
##                                            ``serial-@ttyS0.service.d`` and
##                                            ``serial-@.service.d`` pass
## ``agent-management-path-dropin-ignores-unit-aliases``  the drop-in
##                                            directories of management
##                                            units' aliases (``dbus-.service``
##                                            via networkd's D-Bus alias) are
##                                            not derived
## ``agent-management-path-allows-login-slices``  slices are not management
##                                            units: drop-ins for
##                                            ``user.slice``, ``user-.slice``,
##                                            ``user-<uid>.slice``,
##                                            ``-.slice`` and ``slice`` pass
##                                            (decision 37)
## ``agent-management-path-allows-session-units``  login sessions and user
##                                            managers are not management
##                                            units: ``session-.scope``,
##                                            ``session-<n>.scope``,
##                                            ``user@.service`` and its
##                                            instances pass (decision 37,
##                                            extended; decision 38 adds
##                                            systemd-user-sessions and
##                                            user-runtime-dir@)
## ``tmpfiles-scope-unchecked``               a tmpfiles fragment's lines are
##                                            not parsed: any path, /etc
##                                            included, is written by
##                                            systemd-tmpfiles (spec §4.1)
## ``agent-management-path-ignores-tmpfiles`` an agent apply's tmpfiles rule
##                                            may act on /run/nologin and the
##                                            other management paths under
##                                            the tmpfiles class
## ``agent-management-path-names-fail-open``  a unit whose names systemd
##                                            cannot give is judged by its
##                                            own name alone
## ``agent-repin-keeps-allow-list``           ``agent-repin`` rewrites the
##                                            hosts file but leaves the fetch
##                                            unit's ``IPAddressAllow=`` on
##                                            the old addresses
## ``addon-agent-accepts-full-pin``           an add-on agent applies a
##                                            source profile pinned for no
##                                            system selection or for mode
##                                            ``full``
## ``full-host-restart-forgets-pending``      a full host's apply records no
##                                            pending restart, so a consumer
##                                            whose secret an early-returning
##                                            apply materialised is never
##                                            restarted
## ``full-host-boot-secrets-unlocked``        a full host's boot secrets step
##                                            writes without the host and
##                                            state apply locks
## ``unit-prefix-unchecked``                  a unit that runs from the
##                                            prefix of an activity edge its
##                                            host does not select is planned
## ``unit-prefix-bodies-only``                that check reads unit bodies
##                                            only, not drop-ins, health
##                                            checks, files or accounts
## ``failed-consumer-left-failed``            a unit whose secrets an apply
##                                            or the re-assert materialised
##                                            is try-restarted even when it
##                                            has failed (left failed)
## ``state-units-not-checked``                a state backup or restore runs
##                                            whatever its units' control
##                                            groups say
## ``state-units-not-held``                   a state backup holds none of
##                                            its units (one can start again
##                                            before the conversion)
## ``state-archive-unchecked``                a restore reads an archive
##                                            whose SHA-256 it did not check
## ``state-restore-unverified``               a restore renames a staged
##                                            tree into place unchecked
## ``apply-ignores-carried-state``            an apply starts a unit whose
##                                            carried state is not restored
## ``import-writes-skeleton``                 the import keeps a copy of
##                                            its skeleton under ``/etc``
## ``pending-by-receipt-only``                carried state counts as
##                                            restored by the receipt
##                                            alone, whatever root it names
## ``carried-reach-by-unit-name``             the carried-state wait matches
##                                            units by name, not by what
##                                            they can reach
## ``owner-ids-unchecked``                    a carried tree's owner ids
##                                            are not compared with the
##                                            accounts the apply uses
## ``apply-ignores-hold``                     an apply runs while a state
##                                            backup holds the host
## ``hold-runtime-only``                      the hold is written in /run
##                                            (lost at a reboot)
## ``hardlinks-unchecked``                    the tree digest passes a file
##                                            with several hard links
## ``restore-leaves-staging``                 a retried restore leaves an
##                                            earlier staging directory
## ``restore-writes-dense``                   a restore writes zero blocks
##                                            (the file is not sparse)
## ``keep-without-mount-requirement``         a unit with a kept directory
##                                            gets no RequiresMountsFor=
## ``restore-after-start``                    the switch restores preserved
##                                            bytes after step 7 starts
##                                            the units (the old order)
## ``revert-refuses-restored``                a revert refuses a file the
##                                            failed switch restored
## ``import-copies-env-secret``               the import copies a secret
##                                            Environment= value into the
##                                            skeleton
## ``sink-credential-has-read-scope``         the Evidence sink answers a
##                                            list or a read from an
##                                            appender's credential
## ``ship-deletes-before-ack``                the shipping unit deletes an
##                                            outbox entry before the sink
##                                            acknowledged it
## ``attestation-unsigned``                   the attestation signature
##                                            covers other bytes than the
##                                            statement
## ``attestation-claims-host``                the statement's scope says
##                                            host attestation and drops
##                                            what it does not cover
## ``check-silence-as-idle``                  the off-host check reports a
##                                            silent detector as live-idle
## ``check-skips-attestation``                the off-host check compares
##                                            no attestation (DET-AO-9)
## ``lag-detector-disabled``                  the off-host check raises no
##                                            lag alert (DET-AO-10)
## ``tick-records-no-detection``              a tick's outcome leaves no
##                                            detection record
## ``evidence-ship-unrestricted-egress``      the shipping unit has no
##                                            egress allow-list
## ``evidence-ship-sees-agent-keys``          the shipping unit can read
##                                            the attestation and recipient
##                                            keys
## ``receipt-trusts-inode``                   the restore receipt counts a
##                                            directory as restored on its
##                                            device and inode alone
## ``account-as-written``                     a service's account is taken
##                                            as written (no specifiers,
##                                            no static account under
##                                            DynamicUser=yes, no uid
##                                            alias, no memberships)
## ``reach-host-dropins-ignored``             reach reads the profile's
##                                            drop-ins only, not the host's
## ``reach-timer-dropins-unread``             a profile timer is read
##                                            without its drop-ins
## ``reach-path-unit-paths-ignored``          a path unit's watched paths
##                                            reach nothing
## ``restore-requirement-by-manifest-only``   no apply adds the restore
##                                            requirement; only install-
##                                            unit's manifest units have it
## ``reach-values-as-text``                  setting values read as round 4
##                                           did: booleans from
##                                           yes/true/1/on only,
##                                           ProtectSystem= lower-cased
## ``confined-without-nnp-or-groups``        a confined service need not
##                                           have NoNewPrivileges=yes, and
##                                           may hold a privileged group
## ``account-dynamic-name-from-stem``        DynamicUser=yes without User=
##                                           names the account after the
##                                           unit's prefix and instance
## ``account-nss-unread``                    the account lookup reads no
##                                           userdb records and is always
##                                           authoritative
## ``reach-alias-dropins-unread``            reach reads the drop-ins of
##                                           the unit's own name only, not
##                                           of its aliases
## ``reach-stale-generation-dropins-skipped``reach skips every
##                                           50-repro-*.conf in the unit's
##                                           directory, declared or not
## ``restore-requirement-skips-activated``   the restore requirement is not
##                                           given to units the profile
##                                           starts but does not define
## ``restore-requirement-skips-dropin-targets`` the restore requirement is
##                                            not given to a unit only a
##                                            profile drop-in reaches
## ``unit-lines-continue-as-text``           round 5's line reading: a line
##                                           ending in ``\\`` or ``\ `` joins
##                                           the next (A13 review round 6)
## ``exec-first-command-only``               only the first command of an
##                                           ``Exec*=`` line is read
## ``alias-chain-first-link-only``           only a link straight to the unit
##                                           is an alias; a link to a link
##                                           is not followed
## ``dependency-links-unread``               host ``.wants/``, ``.requires/``
##                                           and ``.upholds/`` links are not
##                                           read
## ``requirement-name-not-reserved``         a profile drop-in named
##                                           ``state-restore`` replaces the
##                                           restore requirement
## ``privileged-daemons-unread``             polkit rules and D-Bus policy
##                                           are not read (§13 decision 58)
## ``restore-requirement-skips-closure``     a unit started only through a
##                                           distribution unit's dependencies
##                                           gets no requirement (decision 60)
## ``addon-live-reach-skipped``              the add-on switch does not run
##                                           the carried-state cross-check
## ``infra-live-reach-skipped``              a full apply does not run the
##                                           carried-state cross-check
##                                           (decision 59)
## ``optional-paths-ignored``              a ``-``-prefixed (optional) path
##                                           is taken as granting nothing
## ``live-units-chosen-after-writes``      the add-on switch chooses the
##                                           units it re-checks at step 6,
##                                           after its own reloads ran the
##                                           host's generators
## ``post-reload-refusal-skipped``           the carried-state refusal is not
##                                           decided again after a switch's
##                                           reload
## ``boot-closure-reads-generation-dropins`` the boot closure reads the
##                                           ``50-repro-*`` drop-ins an
##                                           earlier generation wrote as the
##                                           host's (decision 60)
## ``polkit-subject-rebind-trusted``         a polkit rule that rebinds
##                                           ``subject`` is judged by its
##                                           ``subject`` guards (decision 58)
## ``polkit-disjunction-unread``             a disjunction of excluding subject
##                                           terms keeps nothing out (F2,
##                                           decision 58 as amended 2026-12-02)
## ``guard-loose-operators-split``           a polkit condition with ``||``,
##                                           ``?:`` or ``,`` at its top level is
##                                           split at ``&&`` anyway (F2 audit)
## ``template-live-by-name``                the live check reads a template
##                                           by its own name, which systemd
##                                           refuses (decision 135)
## ``triggers-left-running``               neither the full apply nor the
##                                           add-on switch stops or holds
##                                           the triggers of held units
##                                           (decision 151)
## ``revert-starts-unstartable-trigger``   the revert's step 7 starts a
##                                           trigger it recorded as
##                                           unstartable (decision 160)
## ``recover-skips-triggers-after-marker`` recover retries the triggers to
##                                           restart only when no marker
##                                           was pending (decision 160)
## ``trigger-restart-failure-ignored``     a trigger that does not start
##                                           again is dropped, and the
##                                           switch goes on (decision 160)
## ``triggers-of-running-units-stopped``   every active trigger of a held
##                                           unit is stopped, also one whose
##                                           unit runs (decision 151)
## ``fired-from-driver-starts-only``       the triggers to fire again are
##                                           taken from the drivers' starts
##                                           alone (decision 152)
## ``fired-instance-unmapped``             an instance trigger's unit is
##                                           not mapped to its judged
##                                           template (decision 152)
## ``requirers-of-refused-released``       a unit that requires a refused
##                                           unit is released (decision 153)
## ``trigger-repointing-ignored``          a trigger the generation re-points
##                                           at a held unit is left running
##                                           when its live unit runs
##                                           (decision 151, round 10)
## ``left-alone-triggers-forgotten``       a trigger the hold left alone is
##                                           not started again at release
##                                           (decision 151, round 10)
## ``template-trigger-instances-unlisted`` a held template's loaded
##                                           instance triggers are not looked
##                                           for (decision 152, round 10)
## ``live-check-triggers-in-memory``       the full apply keeps the triggers
##                                           of its hold in memory only
##                                           (decision 151, round 10)
## ``template-requirer-shown-by-name``     a template that requires a
##                                           refused unit is shown by name,
##                                           which systemd refuses (decision
##                                           153, round 10)
## ``unjudged-requirers-released``         no unit the live check does not
##                                           judge is held as a requirer, by
##                                           any path: files, systemd's view
##                                           before the writes, the post-reload
##                                           hold (decisions 171 and 177)
## ``restart-success-by-exit-code``        a restart's exit code is taken as
##                                           its outcome (round 11, H1)
## ``retire-without-confirmed-restore``
##     a retire goes ahead without a confirmed restore (round 15, decision 195)
## ``retire-leaves-requirements``
##     a retire leaves the generations' requirement drop-ins behind (round 15, decision 195)
## ``retire-requirements-first``
##     a retire removes the requirements before the marker (round 15, decision 195)
## ``self-named-link-read-as-alias``
##     a unit file linked under its own name is read as an alias loop
##     (round 15, ubuntu-26.04's dracut links)
## ``unit-own-link-unfollowed``
##     a unit that is itself a link is read under its own name only, so
##     ``default.target -> multi-user.target`` loses multi-user.target's
##     dependency directories (F1b, ``systemctl set-default``)
## ``restore-requires-whole-set``
##     a restore requires every unit of the set stopped, whatever it is
##     about to write (round 15, decision 198)
## ``secret-put-user-profile-only``
##     a secret put judges its consumers in the user profile alone (round 15, decision 190)
## ``secret-put-unjudged``
##     a secret put restarts its consumers on what systemd loaded, unjudged (round 15, decision 190)
## ``restore-holds-sysinit``
##     the restore unit is ordered Before=sysinit.target again (round 15, decision 191)
## ``restore-removes-filled-placeholder``
##     the restore removes its target recursively before the rename (round 15, decision 191)
## ``restore-unbounded``
##     the restore unit has no TimeoutStartSec= (round 15, decision 191)
## ``essential-restore-requirement-allowed``
##     an apply that gives an essential unit the restore requirement is not refused (round 15, decision 192)
## ``dropin-refusal-before-writes-skipped``
##     the refusal of a prefix or template drop-in that re-points triggers is not called before writes (round 15)
## ``polkit-statement-in-expression-unread``
##     a polkit statement ASI, a label or a method body puts inside an expression is never judged (round 17, decision 58)
## ``polkit-regex-hides-return``
##     the polkit lexer reads a regular expression literal's ``/`` as division and a template literal as one token (round 17, F6)
## ``polkit-property-name-as-keyword``
##     the polkit lexer reads a property name after ``.`` (``o.do``, ``o.if(``) as a keyword (round 17, F7)
## ``polkit-block-no-progress``
##     the polkit reader reads a block whose statement does not advance (a stray ``)`` or ``]``) forever (round 17, F8)
## ``polkit-modern-syntax-read``
##     the polkit reader reads ES2015+ syntax (``class A extends /"/...``) as it reads ES5 (round 17, F9)
## ``polkit-es5-gate-unread``
##     the polkit lexer reads ES2015+ punctuation (``...typeof /"/``) as ES5, and a word after ``..`` as a property (round 17, F10)
## ``acls-unchecked``
##     a state directory entry with an extended POSIX ACL passes the digest and the backup (round 17, §11.1)
## ``verify-skips-declared-attributes``
##     ``addon verify`` compares a copy's bytes only, not its declared mode and group (round 17, §7.2)
## ``addon-essential-requirement-allowed``
##     the add-on switch gives an essential unit the restore requirement unrefused (round 17, decision 192)
## ``dead-apply-dropin-refusal-skipped``
##     a full apply that adopts a dead apply's units, judging none itself, skips the trigger drop-in refusal (round 17, decision 177)
## ``interrupted-apply-unrecorded``
##     an apply that raises between its hold and its release records nothing (round 14, the known gap closed)
## ``trigger-targets-by-name``
##     a profile trigger's Service=/Unit= target is matched as written, not by its Id= (round 14, N2)
## ``prefix-trigger-dropins-allowed``
##     a prefix, template or type-wide drop-in setting Service=, Unit= or Sockets= is let through (decision 177, 2026-11-18)
## ``late-essential-report-dropped``
##     a late essential trigger's failure is dropped and the apply passes (decision 177(c), 2026-11-18)
## ``restart-digest-counts-requirement``
##     the restart record's digest counts the carried-state requirement's drop-ins (round 13, M-A)
## ``dead-template-instances-unrecorded``
##     a dead apply's record names a template without its running instances (round 13, M-B)
## ``dead-judged-was-active-lost``
##     a unit both judged and held by a dead apply loses its "ran before" (round 13, M-B)
## ``host-trigger-dropins-unread``
##     a profile drop-in on a host trigger unit, and Sockets=, are not read as triggers (round 13, M-C)
## ``post-reload-essential-triggers-held``
##     an essential trigger systemd names after the reload is stopped and held (round 13, M-C)
## ``requirer-triggers-unheld``
##     a held requirer's triggers are left running (round 13, M-F)
## ``accept-socket-template-unmapped``
##     recover reads an Accept=yes socket's targets from Triggers= only (round 13, M-D)
## ``trigger-unreadable-counted-started``
##     a trigger systemd cannot be asked about counts as started (round 13, M-E)
## ``unloadable-trigger-counted-removed``
##     a masked or unloadable trigger counts as removed (round 13, L1)
## ``fixing-starts-dependant-of-failed-trigger``
##     the fixing path starts a dependant whose trigger just failed (round 13, L4)
## ``unit-names-unreadable-as-written``
##     a unit name systemd cannot be asked about is matched as written (round 13, L2)
## ``requirers-unreadable-skipped``
##     a unit systemd cannot be asked about is read as required by nothing (round 13, L2)
## ``template-aliases-unresolved``
##     a template is matched by the name written, not its alias's target (decision 177(a), 2026-11-17)
## ``dead-apply-holds-lifted``             round 11's order: the next apply
##                                           lifts every hold a dead apply
##                                           left, a judged service's
##                                           included, and starts its
##                                           triggers before its own check
##                                           (round 12, M3; supersedes
##                                           round 11's
##                                           live-check-restart-before-stale-
##                                           holds-cleared, whose early
##                                           restart no longer exists)
## ``recover-lifts-unit-holds``            recover lifts a dead apply's hold
##                                           on a judged service, not only
##                                           the triggers' own (round 12, M3)
## ``recover-starts-trigger-of-held-unit`` recover lifts the hold of, and
##                                           starts, a recorded trigger whose
##                                           unit a dead apply still holds
##                                           (decision 180's clarification)
## ``recover-keeps-trigger-holds``         recover starts a recorded trigger
##                                           without lifting its own hold
##                                           (round 12, recover's stale-hold
##                                           clearing)
## ``alias-names-unresolved``              a unit is matched by the name a
##                                           file used, not systemd's Id=
##                                           (round 12, M1)
## ``judged-template-shown-by-name``       a judged template's requirers are
##                                           read by showing the template,
##                                           which systemd refuses (round 12,
##                                           M1)
## ``essential-judged-units-held``         a judged essential unit is held
##                                           (round 12, M1)
## ``essential-triggers-held``             an essential trigger is held
##                                           (round 12, M1)
## ``target-units-held``                   a .target that requires a judged
##                                           unit is held (round 12, "never
##                                           hold .target units")
## ``full-apply-fixing-skips-starts``      a full apply commits a resolution
##                                           without starting what it
##                                           resolved (round 12, M2)
## ``full-apply-clears-with-errors``       a full apply with errors clears
##                                           resolved entries (round 12, M2)
## ``fixing-start-unreadable-skipped``     the fixing path skips a unit
##                                           systemd cannot be asked about
##                                           and clears its entry (round 12)
## ``boot-record-starts-block``            at boot the records of triggers
##                                           are started with blocking starts
##                                           (round 12, M4)
## ``boot-fixing-starts-block``            a boot replay's fixing starts block
##                                           and its commit clears them
##                                           unconfirmed (round 12, M4)
## ``empty-requires-resets``               an empty ``Requires=`` resets the
##                                           list (round 11, M4)
## ``template-requirers-skipped``          a template requirer is not held
##                                           (round 11, M3)
## ``requirers-from-files-only``           systemd's reverse dependencies are
##                                           not read before the writes
##                                           (decision 177)
## ``requirer-files-unread``               the generation's files are not
##                                           read for requirers (decision 177)
## ``post-reload-requirers-released``      a requirer systemd names only after
##                                           the drivers' reload is not held
##                                           (decision 177)
## ``essential-requirers-held``            an essential unit is held instead
##                                           of the apply refused (round 11)
## ``dependants-do-not-block``             a recorded dependant does not block
##                                           an apply (round 11, M1)
## ``fixing-switch-skips-starts``          the fixing switch starts nothing it
##                                           resolved (round 11, H2)
## ``record-outside-host-lock``            recover changes the record of
##                                           triggers outside the host apply
##                                           lock (round 11, M2)
## ``switch-ignores-restart-record``       an add-on switch does not check
##                                           the record of triggers to
##                                           restart (decision 160, round 10)
## ``fixing-apply-refused``                no generation resolves an entry
##                                           of the record of triggers to
##                                           restart (round-10 owner decision)
## ``partial-fix-accepted``                a generation that resolves one
##                                           recorded trigger goes through
##                                           with others still on record
##                                           (decision 170)
## ``restart-record-after-held``           a revert drops a trigger from the
##                                           held record before it is on the
##                                           restart record (round 10)
## ``dependants-started``                  a revert's step 7 starts the units
##                                           that require a recorded trigger
##                                           (round-10 owner decision)
## ``trigger-key-blanks-unread``           a trigger's ``Key = value`` with
##                                           blanks is not read (decision 154)
## ``trigger-accept-unread``               an ``Accept=yes`` socket is read
##                                           as triggering its namesake
##                                           (decision 154)
## ``trigger-instance-unmapped``           a trigger naming a template's
##                                           instance is not ordered after the
##                                           template (decision 154)
## ``trigger-edges-omitted``               the planner orders no socket,
##                                           timer or path unit after the
##                                           unit it triggers (decision 137)
## ``live-check-call-site-reverted``       the add-on switch's call site
##                                           decides step 6's reload and
##                                           judgement from a unit-file
##                                           change alone, not through
##                                           ``liveCheckAtStep6`` (red on
##                                           the adopt gate's case 2e)
## ``start-holds-after-driver-writes``     the add-on switch writes its
##                                           start holds at step 6, after
##                                           the drivers' reloads loaded
##                                           the generation (decision 136)
## ``narrowed-live-set``                     the add-on switch judges and
##                                           holds no unit in a switch that
##                                           changes no unit file (red in
##                                           t_addon_carried_state_fails_closed
##                                           and in the adopt gate's case
##                                           2e, a credentials-only switch)
## ``reissue-skips-targets``                 after a full apply's live check,
##                                           the start jobs of the targets the
##                                           drivers started are not
##                                           re-issued (decision 79)
## ``reissue-skips-sockets``                 the same for sockets
## ``reissue-skips-unit-state``              the same for a ``systemd.unitState``
##                                           start (2026-11-14)
## ``reissue-skips-timers``                  the same for a ``systemd.systemTimer``
##                                           start
## ``shared-hold-lifted-by-passed-instance`` a passed template instance lifts the
##                                           hold its refused sibling shares
## ``refusal-holds-every-unit``              one refused unit keeps every
##                                           judged unit held and down
## ``trigger-fired-under-hold-not-started``  a timer or path unit's trigger that
##                                           fired under the hold does not
##                                           get its service started
## ``adopt-without-profile``                 ``repro system adopt`` takes
##                                           drifted bytes the profile does
##                                           not declare (decision 61)
## ``reach-values-as-text-without-live-check``  ``reach-values-as-text``,
##                                           and a full apply does not run
##                                           the carried-state cross-check
##                                           (as ``infra-live-reach-
##                                           skipped``): the conversion
##                                           gate's falsifier of the static
##                                           reading, which the live check
##                                           otherwise catches as well
## ``reach-alias-dropins-unread-without-live-check``  the same for
##                                           ``reach-alias-dropins-unread``
## ``account-dynamic-name-from-stem-without-live-check``  the same for
##                                           ``account-dynamic-name-from-
##                                           stem``
## ``plan-ignores-profile-digest``           an apply of a stored plan does
##                                           not compare the plan's profile
##                                           digest with the text it runs
## ``full-apply-keeps-undeclared-dropins``   a full apply leaves the
##                                           drop-ins an earlier generation
##                                           declared and this one does not
## ``install-unit-reads-host-manifest``      install-unit and restore
##                                           --root read the running host's
##                                           carried directory
## ``live-reach-unchecked``                  the switch does not re-judge
##                                           reach from systemctl show
## ``receipt-no-fsync``                       the restore receipt is
##                                            renamed into place with
##                                            neither its file nor its
##                                            directory fsync'd
## ``reach-ignores-privileged-commands``      a "+"/"!" Exec*= command and
##                                            PermissionsStartOnly= do not
##                                            widen a unit's reach
## ``reach-dropin-judged-alone``              a collision="dropIn" unit is
##                                            judged by its drop-in only
## ``reach-trigger-units-reach-nothing``      what a unit activates (Wants=,
##                                            a timer's Unit=, ...) is not
##                                            followed
## ``backup-without-host-lock``               the backup runs without the
##                                            host apply lock and is not
##                                            re-checked after the hold
## ``restore-not-required-by-units``          the carried units do not
##                                            require the restore unit
## ``restore-unordered``                      the restore unit and the
##                                            carried units' drop-in carry
##                                            no ordering
## ``restore-required-by-link``               the requirement is a link in
##                                            .requires/ (removed by a
##                                            disable or a preset)
## ``carried-check-not-under-lock``           an apply does not decide
##                                            carried state again under the
##                                            host lock
## ``reach-default-allow``                    what the reach analysis does
##                                            not understand is allowed
##                                            (round 2's behaviour)
## ``reach-paths-as-text``                    reach compares paths as text
##                                            and ignores the legacy
##                                            ReadWriteDirectories=
## ``missing-manifest-allowed``               a manifest missing where
##                                            carried state was installed
##                                            counts as none
## ``engine-tick-unrecorded``                 the full engine's agent tick
##                                            on an add-on host leaves no
##                                            evidence record
## ``egress-observer-not-installed``          the egress observer's unit
##                                            never loads its nftables
##                                            table
## ``evidence-keys-adopted``                  creating the evidence keys
##                                            does not refuse keys that
##                                            are already there
## ``reassert-skips-digest-check``            the store verification after
##                                            boot compares no digest
## ``lag-from-newest-copy``                   DET-AO-10 counts a host's lag
##                                            from the newest re-signed copy
## ``evidence-path-rate-limited``             the shipping units keep the
##                                            default start/trigger limits
## ``check-ignores-ship-delay``               the check reads a stalled
##                                            shipping unit as live
## ``egress-state-survives-reload``           egress counts are compared
##                                            across a table reload
## ``egress-instance-ignores-boot``           a table loaded at another
##                                            boot, with the same handle,
##                                            is the same instance
## ``check-status-ignores-silence``           a detector's status is
##                                            live-idle beside its silence
##                                            alert
## ``check-forgets-enrolled-key``             the check ignores the hosts
##                                            file's enrolled key
## ``uninstall-keeps-fetch-state``            uninstall leaves the fetch
##                                            unit's state directory
## ``store-verify-trusts-receipt``           store verification expects
##                                            the digest the verified
##                                            path's own receipt names
## ``reassert-nft-in-own-netns``              the re-assert lists nftables
##                                            tables in its own private
##                                            network namespace
## ``reassert-store-trigger-missing``         a quarantined store object
##                                            in use is reported as
##                                            ``store-object-missing``
## ``custody-skips-file-sources``            the switch's store custody
##                                            leaves out the store files
##                                            an ``fs.systemFile`` copies
## ``custody-skips-closures``                 ... and the apt closures
## ``custody-admits-undigested``              an object with no recorded
##                                            digest is admitted on a host
##                                            under custody
## ``custody-cache-ignores-signature``        the digest cache answers for
##                                            a path whatever changed in it
## ``recovery-discards-evidence``             a recovered object's altered
##                                            bytes are deleted, not kept
## ``recovery-trusts-store-bytes``            a files prefix is recovered
##                                            from its own altered copy
## ``evidence-path-changed-only``            the shipping path unit uses
##                                            ``PathChanged=`` and a run
##                                            lists the outbox once (D1)
## ``sink-cli-equals-only``                   the sink's options parse
##                                            only as ``--name=value`` (D2)
## ``check-ignores-acks``                     an acknowledged detection
##                                            still alerts (D4)
## ``check-ignores-containment``              a contained host's agent
##                                            reads as silent (D5)
## ``contain-unsigned``                       the containment record is
##                                            not attested (D5)
## ``refusal-names-no-copy``                  the refusal record names no
##                                            staging copy or compiler (D6)
## ``handover-unverified``                    a key hand-over is followed
##                                            unverified (D7)
## ``check-ignores-probe-announcement``       the announced credential
##                                            self-test alerts (D9)
## ``sink-payload-unescaped``                 the sink prints a payload's
##                                            bytes raw (D3)
## ``apt-closure-member-stays-missing``       a closure whose union is
##                                            realised leaves a missing
##                                            member unrealised (review 1)
## ``fetch-skips-missing-member``             the fetch stages a member's
##                                            archive only when the union is
##                                            missing (review 1)
## ``fetch-unit-paths-diverge``               re-pinning renders the fetch
##                                            unit without its observed-unit
##                                            directives (review 2)
## ``containment-unbound``                    any attested containment
##                                            record counts, whatever its
##                                            statement (review 3)
## ``handover-to-enrolled-id``                a hand-over to an enrolled id,
##                                            or the sender's own, is
##                                            followed (review 4)
## ``retired-without-successor-ok``           a retired id without an
##                                            enrolled successor raises
##                                            nothing (review 4)
## ``tree-tear-by-shape``                     any static tree missing a file
##                                            is repaired as a crash tear
##                                            (review 5)
## ``contained-agent-applies``                the engine agent ticks and
##                                            applies on a contained host
##                                            (review 6)
## ``lag-ignores-check-state``                lag counts from the archive's
##                                            re-signed copy, not the
##                                            check's own first-seen state
##                                            (review 7)
## ``path-unit-not-migrated``                 the own-object migration
##                                            leaves a stale shipping path
##                                            unit (review 8)
## ``ack-by-sequence-only``                   an acknowledgement handles
##                                            every alert of its record
##                                            (review 9)
## ``custody-forgets-before-rebuild``         custody drops the expected
##                                            digest before the rebuild is
##                                            verified (review 10)
## ``evidence-copy-unbounded``                an altered object's cross-
##                                            filesystem copy has no size
##                                            bound (review 10)
## ``ship-no-backoff``                        the shipping unit retries a
##                                            failing upload with no backoff
##                                            (review 11)
## ``outbox-temporary-inside``                an outbox entry's temporary
##                                            file is written inside the
##                                            outbox (review 11)
## ``custody-prefixes-only``                  a store path outside every
##                                            prefix is not named to custody
##                                            (review 12)
## ``egress-ignores-counter``                 refused packets the full sets
##                                            do not attribute raise nothing
##                                            (review 13)
## ``evidence-aged-by-mtime``                 store evidence ages by its
##                                            mtime, not its name's stamp
##                                            (review 14)
## ``uninstall-discards-evidence-silently``   uninstall removes kept store
##                                            evidence without being told to
##                                            (review 14)
## ``self-test-any-verb``                     a self-test window absorbs any
##                                            verb, any number of times
##                                            (review 15)
## ``hosts-retired-fifth-only``               the hosts file's retired@ is
##                                            read only in the fifth field
##                                            (review 16)
## ``custody-ignores-leftovers``             an object a crashed recovery
##                                            renamed aside is never filed
##                                            as evidence (review 10)
## ``custody-skips-unrecorded``               an evidence entry a crash left
##                                            without its record is never
##                                            recorded (review 10)
## ``custody-rebuild-unsynced``              a recovered object is recorded
##                                            before its rebuilt bytes are
##                                            synced (review 10)
## ``ship-runs-concurrently``                two shipping runs ship the
##                                            same entry at once (review 3,
##                                            found by the drill gate)
## ``containment-duplicate-is-replay``        a containment statement
##                                            delivered twice reads as a
##                                            replay (review 3)
## ``probe-shares-connection``                the credential self-test's
##                                            probes use the appender's
##                                            connection (round 2)
## ``lag-state-fails-open``                   an unreadable check state
##                                            reads as empty and an
##                                            unwritable one is ignored
##                                            (round 2)
## ``ack-detections-only``                    only a detection or a refused
##                                            verb can be acknowledged
##                                            (round 2)
## ``successor-chain-one-step``               a retired id's successor must
##                                            itself be live; the chain is
##                                            not followed (round 2)
## ``ship-backoff-reaches-timeout``           the backoff ceiling and the
##                                            shipping unit's timeout are
##                                            both 300 s (round 2)
## ``egress-cap-advances-all``                destinations past the per-
##                                            check cap advance in the
##                                            state, unrecorded (round 2)
## ``uninstall-ignores-asides``               uninstall does not file an
##                                            object left aside (round 2)
## ``tree-marker-on-reuse``                   the tree marker is written for
##                                            every realisation and kept on
##                                            failure (round 2)
## ``containment-sequence-unsynced``          the containment sequence is a
##                                            bare counter, written without
##                                            fsync (round 2)
## ``egress-unit-ignores-table``              the egress observer unit does
##                                            not name the table it loads
##                                            (round 2)
## ``egress-unit-ignores-host-ruleset``       the egress observer unit is
##                                            not tied to the host's
##                                            ``nftables.service``, so its
##                                            flush leaves the table
##                                            deleted (reprobuild-pm issue
##                                            2026-11-16)
## ``egress-ignores-counter-reset``           a count of the egress table
##                                            that went down in place is not
##                                            noticed, so the check does not
##                                            start over and unattributed
##                                            packets after it stay hidden
##                                            (reprobuild-pm issue
##                                            2026-11-18)
## ``egress-shortfall-while-set-not-full``  the egress check reports a
##                                            shortfall as unattributed
##                                            packets while no set is
##                                            full (reprobuild-pm issue
##                                            2026-11-21)
## ``egress-reset-bound-ignores-set-reset``   the check that sees the
##                                            egress counter fall takes
##                                            each element's gain since
##                                            the last check, though an
##                                            element's count fell with
##                                            it (reprobuild-pm issue
##                                            2026-11-21)
## ``egress-unread-instance-compared``        two egress checks that could
##                                            not read the table's
##                                            instance compare their
##                                            counts (reprobuild-pm issue
##                                            2026-11-21)
## ``sink-close-in-finally``                  the sink's connection handler
##                                            awaits its close in a finally,
##                                            as before; red under Nim 2.2.4
##                                            (round 3)
## ``egress-owed-by-listing``                 owed egress destinations are
##                                            taken in the set's listing
##                                            order (round 3)
## ``egress-owed-dropped-at-reload``          owed egress destinations are
##                                            forgotten at a table reload
##                                            (round 3)
## ``egress-state-empty-is-valid``            an empty or headerless egress
##                                            state reads as a first check
##                                            (round 3)
## ``check-state-empty-is-valid``             an empty check state reads as
##                                            a valid empty state (round 3)
## ``probe-undelivered-is-refused``           a forbidden-verb probe with no
##                                            reply counts as refused (round
##                                            3)
## ``ack-rules-cli-only``                     the sink appends, and the
##                                            check honours, any
##                                            acknowledgement (round 3)
## ``uninstall-discards-unrecorded``          uninstall records nothing it
##                                            discards, and does not wait
##                                            for the sink (round 3)
## ``alert-seq-zero-is-none``                an alert on the sink store's
##                                            first entry (sequence 0)
##                                            prints and matches as one
##                                            without a sequence
## ``allow-source-field``                     the record redaction lets a
##                                            ``source`` field through
##                                            (round 4)
## ``uninstall-skips-ack-refusal``            uninstall discards when the
##                                            sink received the records but
##                                            did not acknowledge them
##                                            (round 4, decision 56)
## ``override-unrecorded``                    the explicit override
##                                            discards without writing its
##                                            signed record (decision 62)
## ``seq-zero-sentinel``                      sequence 0 reads as "no
##                                            sequence" in the sink's
##                                            commands, a retirement and a
##                                            beat before a containment
##                                            (round 4)
## ``containment-skew-ignored``               a containment stated more
##                                            than 10 minutes from its
##                                            receipt is honoured (round 4)
## ``signer-close-in-finally``                the Distributed Execution
##                                            signer awaits its close in a
##                                            finally, as before; red under
##                                            Nim 2.2.4 (round 4; the
##                                            signer's own switch,
##                                            ``repro_distributed_worker/
##                                            signer``)
## ``signer-constant-tuple-return``          the signer's client returns a
##                                            refusal as a constant tuple
##                                            literal, as before; SIGSEGV
##                                            under Nim 2.2.4 (round 4)
## ``override-signs-other-bytes``            the override record's signature
##                                            is over other bytes than the
##                                            file holds (decision 64)
## ``override-empty-signature``               the override record's signature
##                                            file is empty (decision 64)
## ``override-keyless-unsigned``              without the attestation key the
##                                            override writes an unsigned
##                                            record and discards (decision
##                                            63)
## ``override-write-error-swallowed``         an override record that cannot
##                                            be written does not stop the
##                                            discard (decision 62)
## ``sim-stop-in-finally``                    a CONTROL, not a falsifier: the
##                                            simulator's TLS smoke pass as
##                                            before round 4 (peers stopped
##                                            in a finally no return leaves
##                                            through); green under Nim
##                                            2.2.4 too (round 5)
## ``fresh-skips-included``                   fresh_binary ignores files a
##                                            module includes (decision 65)
## ``fresh-skips-outside-tree``               fresh_binary ignores modules
##                                            from outside the tree
##                                            (decision 65)
## ``fresh-skips-c-sources``                  fresh_binary ignores the C files
##                                            compiled with {.compile.}
##                                            (decision 65, round 6)
## ``fresh-skips-headers``                    fresh_binary ignores the headers
##                                            those C files include
## ``fresh-skips-static-reads``               fresh_binary ignores staticRead
##                                            and staticExec inputs
## ``fresh-ignores-list-binary``              fresh_binary accepts a list
##                                            written for another binary
## ``fresh-ignores-listings``                 fresh_binary does not check a
##                                            listed directory's entries
##                                            (decision 80)
## ``fresh-accepts-user-config``              fresh_binary accepts a helper
##                                            built without --skipUserCfg
##                                            (decision 142)
## ``fresh-accepts-nimble-path``              fresh_binary accepts a helper
##                                            built without --noNimblePath
## ``fresh-trusts-mtime``                     fresh_binary does not compare a
##                                            source's bytes with its listed
##                                            sha256 (an edit that keeps an
##                                            old timestamp is accepted)
## ``override-sig-write-error-swallowed``     a failed signature write does
##                                            not stop the discard (round 6)
## ``override-rollback-removes-sig``         an intent record whose write
##                                            failed after its rename loses
##                                            its signature (decision 81)
## ``discard-verify-ignores-completion``      verify-discard-record reports
##                                            "completed" from the intent
##                                            record alone (decision 81)
## ``discard-verify-completion-sig-alone``    a completion signature without
##                                            its record counts as completed
## ``discard-verify-skips-intent-digest``     a completion of another intent
##                                            record counts
## ``discard-verify-skips-completion-signature``  the completion record is
##                                            parsed, not verified: no
##                                            signature, key or schema check
## ``discard-verify-reports-intent-objects``  the verdict lists the intent's
##                                            objects as discarded, whatever
##                                            the completion records (kept
##                                            objects reported discarded)
## ``discard-completion-held-by-cleanup-error`` a cleanup failure after
##                                            the evidence is gone holds
##                                            the completion back (round 8;
##                                            decision 113 withdraws it)
## ``discard-completed-objects-present``      the completion is written while
##                                            a discarded object is still in
##                                            place
## ``discard-failed-removal-counted-as-kept`` a store aside still on disk after
##                                            a failed removal is listed as
##                                            kept with the store, without
##                                            --keep-store
## ``discard-completion-key-read-late``       the completion is signed from
##                                            the key file, which the removal
##                                            took
## ``discard-completion-failure-discards-key`` uninstall goes on to remove the
##                                            attestation key and the state
##                                            when the discard's completion
##                                            could not be written
## ``resume-without-marker``                  a re-run completes the newest
##                                            uncompleted intent, marker or
##                                            not (decision 148)
## ``marker-not-bound-to-intent``             a discard marker is accepted
##                                            for an intent it does not bind
## ``marker-before-sync``                     the discard marker is written
##                                            before the removal is synced
## ``marker-signature-unchecked``             an unsigned or forged discard
##                                            marker is accepted
## ``ledger-copy-removed-with-the-rest``      /var/lib/repro is removed in
##                                            one recursive removal, so a
##                                            part-way failure can take the
##                                            ledger copy (decision 150)
## ``empty-state-root-reported-vaguely``     the failed rmdir of the empty
##                                            /var/lib/repro is reported as
##                                            round 13 did, without saying
##                                            only an empty directory remains
##                                            (decision 161)
## ``empty-state-root-left-unfinished``       a re-run that finds an empty
##                                            /var/lib/repro and no ledger
##                                            stops on the missing ledger
##                                            (decision 161)
## ``state-removal-rerun-unwired``           uninstall never calls the
##                                            re-run that finishes the
##                                            state removal (decision 165)
## ``state-removal-token-not-required``       a re-run removes any tree of
##                                            empty directories under the
##                                            state, token or not
##                                            (decision 165 (a))
## ``pre-bootstrap-root-rmdir``               the state removal and its
##                                            re-run rmdir a directory that
##                                            was a pre-bootstrap root
##                                            (decision 165 (b))
## ``inputs-removed-and-restored``           the pre-bootstrap inputs under
##                                            /var/lib/repro go with the
##                                            state and are written back from
##                                            memory after the ledger copy
##                                            (decision 166)
## ``input-mode-owner-not-restored``          an input's mode and owner are
##                                            not put back (decision 166)
## ``input-metadata-after-ledger-copy``       the mode and owner are put back
##                                            after the ledger copy goes, so
##                                            a crash between them is never
##                                            finished (decision 166)
## ``etc-input-rewritten-in-step-4``         step 4 writes an input /etc
##                                            file's preserved bytes back
##                                            (decision 166)
## ``etc-sweep-rewrites-inputs``              the /etc/repro sweep removes
##                                            the inputs and writes them back
## ``run-repro-rewrites-inputs``              /run/repro's removal does
## ``store-remover-rewrites-inputs``          /repro's removal does
## ``new-floors-removed``                     a sequence floor the add-on's
##                                            agent wrote goes while its key
##                                            stays (decision 168)
## ``prior-mode-captured-after-takeover``     bootstrap records a takeover
##                                            root's prior mode after the
##                                            takeover (decision 167)
## ``unmarked-prior-trusted``                 uninstall takes an unmarked
##                                            ledger's prior mode as captured
##                                            and says nothing (decision 167)
## ``token-dir-unchecked``                    the state-removal token is
##                                            written to and read from any
##                                            directory (decision 165)
## ``token-not-bound-to-install``            a re-run takes a token whose
##                                            directories are not the ones
##                                            its uninstall recorded
##                                            (decision 165)
## ``corrupt-input-record-continues``         an uninstall goes on past a
##                                            corrupt record of a
##                                            pre-bootstrap input
##                                            (decision 166)
## ``record-dir-link-followed``              the uninstall records are
##                                            written by path, following a
##                                            link in their directory's place
##                                            (decision 178)
## ``token-binds-inode-only``                 the token's install binding
##                                            compares inode numbers only
##                                            (decision 165)
## ``bootstrap-leaves-log-dir``               bootstrap does not make the
##                                            uninstall records' directory
##                                            (decision 178)
## ``verify-skips-log-dir``                   verify does not check that
##                                            directory (decision 178)
## ``record-read-by-path``                   the uninstall records are read,
##                                            enumerated and probed by path
##                                            (decision 178)
## ``records-dir-identity-unchecked``         a records directory put in the
##                                            place of the one bootstrap
##                                            made is used (decision 178)
## ``records-dir-left-open``                  bootstrap keeps an existing
##                                            directory's mode (decision 178)
## ``bootstrap-identity-reopened``            bootstrap records the identity
##                                            of a fresh open of the path, not
##                                            of the descriptor it tightened
##                                            (decision 178, A11 round 20)
## ``bootstrap-wiring-reopens``              bootstrap records the identity
##                                            of a fresh open, not the one
##                                            prepareRecordsDir took (A11
##                                            round 21, decision 178)
## ``identity-removed-before-ledger-copy``    uninstall removes the identity
##                                            of the records' directory with
##                                            the rest of the state, before
##                                            the ledger copy (decision 178)
## ``state-gone-from-addon-dir-alone``        the uninstall records'
##                                            directory counts as bound to a
##                                            removed state when the identity's
##                                            directory is gone, whether or not
##                                            the ledger copy is (decision 178)
## ``evidence-ship-runs-as-root``            the shipping unit and its
##                                            confined runs run as root again
##                                            (decision 181)
## ``evidence-ship-unix-sockets``             the shipping confinement allows
##                                            AF_UNIX: PID 1's private socket
##                                            and the system bus reachable
##                                            (decision 181)
## ``ship-decoded-as-root``                   contain, release, uninstall and
##                                            the credential check decode the
##                                            sink's bytes in the calling root
##                                            process (decision 181)
## ``outbox-written-by-path``                 a root writer writes the outbox
##                                            entry by path, through names the
##                                            outbox's owner controls
##                                            (decision 181)
## ``egress-units-unix-sockets``              the egress units may make Unix
##                                            sockets (decision 181)
## ``contain-records-before-quiesce``         contain records its statement
##                                            while the agent can still start
##                                            or finish a tick, so the tick's
##                                            heartbeat lands after the
##                                            containment (decision 51, A11
##                                            round 23b)
## ``contain-busy-unknown-is-idle``          a tick unit whose state systemctl
##                                            cannot report reads as idle to
##                                            contain's wait (decision 51, the
##                                            containment, A11 round 24)
## ``contain-resume-reports-already``         a containment marker naming no
##                                            record reads as a containment
##                                            made (decision 51, A11 round 24)
## ``uninstall-forgets-ship-state``           an incomplete uninstall drops the
##                                            shipping unit's ledger entry with
##                                            the unit, so the re-run leaves the
##                                            dynamic user's outbox (decision
##                                            181, A11 round 24)
## ``apply-skips-egress-reload``             an apply leaves a missing egress
##                                            table missing (decision 187: the
##                                            table reloaded by the observer)
## ``reassert-skips-egress-reload``          the boot re-assertion leaves a
##                                            missing egress table missing
##                                            (decision 187, the table)
## ``read-only-commands-reload-egress``      plan, verify and the egress
##                                            check reload a missing egress
##                                            table (decision 187, read-only)
## ``egress-reset-not-in-heartbeat``         the egress check's heartbeat
##                                            leaves a counter reset out
##                                            (decision 186, heartbeat)
## ``egress-check-unlocked``                 two egress checks run on the
##                                            state at once (decision 186,
##                                            lock)
## ``egress-check-dac-override``             the egress check keeps
##                                            CAP_DAC_OVERRIDE and writes the
##                                            outbox (decision 188, drop
##                                            directory)
## ``egress-drop-follows-links``             the drop harvest reads entries
##                                            by path, following a planted
##                                            link (decision 188, drop
##                                            directory)
## ``egress-drop-leaves-dirs``                 the drop harvest leaves a planted
##                                            directory in the drop directory
##                                            (decision 188, drop, round 26)
## ``ship-backoff-ignores-drop``              the shipping run's backoff does
##                                            not count drop entries the
##                                            harvest could not move (decision
##                                            188, drop, round 26)
## ``harvest-failure-fails-step``             a harvest that cannot read the
##                                            drop directory fails the shipping
##                                            unit's first step (decision 188,
##                                            drop, round 26)
## ``uninstall-ignores-drop``                 uninstall's queued total leaves
##                                            out the drop entries (decision
##                                            188, drop, round 26)
## ``migration-skips-egress-check``          the own-profile migration leaves
##                                            the egress check unit as it was
##                                            installed, CAP_DAC_OVERRIDE and
##                                            all (owner decision 2026-11-26)
## ``migration-skips-ship-identity``          the own-profile migration renews
##                                            only the shipping unit's start
##                                            timeout, so it stays root on a
##                                            host bootstrapped before
##                                            decision 181 (2026-11-26)
## ``legacy-move-unlinks-first``              the legacy (and drop) move
##                                            removes an entry before handing
##                                            it over, so a crash loses it
##                                            (2026-11-26)
## ``legacy-move-skips-outbox``               the legacy move carries the
##                                            state files and leaves the
##                                            legacy outbox's records behind
##                                            (2026-11-26)
## ``legacy-ship-ungated``                    a shipping run ships while the
##                                            legacy move is unfinished
##                                            (2026-11-26)
## ``legacy-left-not-rerun``                  a mark an unfinished legacy move
##                                            left is not cleared by the next
##                                            harvest (round 27, M1)
## ``legacy-outbox-not-dir-raises``           a link or FIFO in the legacy
##                                            outbox's place is not moved
##                                            aside (round 27, M1)
## ``legacy-state-newer-dropped``             the dynamic user's receipt is
##                                            kept over a newer legacy one
##                                            (round 27, L2)
## ``legacy-move-ignores-ship-lock``          the move does not exclude the
##                                            earlier engine's shipping run
##                                            (round 27, L3)
## ``path-unit-ignores-legacy-outbox``        the path unit does not start the
##                                            shipping unit for the legacy
##                                            outbox (round 27)
## ``aside-failure-not-left``                 an entry neither moved aside nor
##                                            removed is not counted as left
##                                            (round 28, M-a)
## ``aside-dir-planted-file-kept``            a file in the aside directory's
##                                            place disables moving aside
##                                            (round 28, M-a)
## ``legacy-outbox-removed-when-empty``       the harvest removes the emptied
##                                            legacy outbox under a writer
##                                            (round 28, M-b)
## ``legacy-move-ignores-confined-lock``      the move does not take this
##                                            engine's shipping lock (round
##                                            28, L3)
## ``confined-lock-root-owned``               the legacy move makes this
##                                            engine's shipping lock as root
##                                            under the unit's umask, and
##                                            nothing repairs it (round 28's
##                                            engine; A11 round 29)
## ``ship-lock-repair-skipped``               a shipping lock an earlier
##                                            engine left root-owned is not
##                                            handed back to the shipping
##                                            user (A11 round 29)
## ``legacy-left-read-by-path``               root reads the legacy-left mark by
##                                            path, following a link and
##                                            blocking on a FIFO (A11 round 30)
## ``enrol-outbox-chmod-by-path``             the enrolment chmods the shipping
##                                            outbox by path, through a link
##                                            its owner planted (A11 round 30)
## ``delegated-count-dir-needs-read``         the shipping run opens root's 0711
##                                            harvest directory for reading, so
##                                            the mark reads as unreadable and
##                                            nothing ships (A11 round 30)
## ``reissue-cites-unchecked``
##     the check honours a containment re-issue without matching its cited original against what it received (A11 round 31)
## ``reissue-liveness-at-reissue``
##     the check judges a re-issue's liveness at the re-issue's own receipt (A11 round 31)
## ``reissue-staleness-skipped``
##     the check skips the 10-minute staleness test for a re-issue (A11 round 31)
## ``reissue-after-release-accepted``
##     the check honours a re-issue citing an original a release came after (A11 round 31)
## ``reissue-counts-when-refused``
##     a refused re-issue still counts as the latest containment record (A11 round 31)
## ``contain-reissue-uncited``
##     contain on a contained host whose record has left writes a fresh, uncited record (A11 round 31)
## ``contain-queued-means-unseen``
##     contain on a contained host whose original containment the outbox still lists records afresh, uncited, and drops every queued containment entry (round 31's reading; A11 round 32)
## ``contain-drops-queued-original``
##     contain drops a queued original containment with the queued re-issues, so its re-issue reaches the sink without it (A11 round 32)
## ``contain-queue-unlocked``
##     contain lists, records and drops the queued containment entries without the shipping lock (A11 round 32)
## ``reissue-newest-by-arrival``
##     the check takes the newest original containment to be the last to arrive, not the highest host sequence (A11 round 32)
## ``reissue-stale-release-ignored``
##     a release the check refused as stale or replayed does not stop a re-issue citing an original before it (A11 round 32)
## ``containment-format-lenient``
##     the containment statement is written replacing only ``\n`` and parsed splitting on ``\r`` too, accepting duplicate and unknown keys and a non-canonical re-issue statement (round 31's format; A11 round 32)
## ``contain-ships-before-stop``              contain ships its record before it
##                                            stops the agent's units (the order
##                                            before the operator's decision of
##                                            2026-12-08; A11 round 30)
## ``egress-units-unhardened``                the egress units carry no MDWE or
##                                            syscall filter (round 28)
## ``egress-check-sees-credential``           the egress check can read the
##                                            sink credential (round 28)
## ``egress-check-filter-without-network-io`` the egress check's syscall filter
##                                            denies the netlink I/O its trace
##                                            makes (the CONF-3 trace gate)
## ``outbox-listed-by-path``                  the outbox is listed by path,
##                                            through a link its dynamic user
##                                            planted (decision 181)
## ``confined-output-unescaped``              a confined run's output reaches
##                                            root's terminal with its control
##                                            bytes (decision 181)
## ``confined-copy-shared``                   every confined run shares one
##                                            binary copy (decision 181)
## ``first-use-without-ledger-copy``         with no identity and no ledger
##                                            copy, the records' directory is
##                                            recorded at first use, a
##                                            swapped one included (decision
##                                            178, A11 round 22)
## ``verify-absent-dir-without-identity-noted`` verify notes, not reports,
##                                            an absent records' directory
##                                            whose identity's directory is
##                                            gone beside a ledger copy
##                                            (decision 178)
## ``token-cleared-before-identity``          bootstrap clears a stale token,
##                                            and keeps a directory it made,
##                                            before it knows the directory
##                                            has a birth time (decision 178)
## ``bootstrap-identity-not-recorded``        bootstrap records no identity
##                                            (decision 178)
## ``unbound-when-no-birth-time``             a records directory with no
##                                            birth time is used unbound, and
##                                            bootstrap goes on (decision 178,
##                                            amended 2026-11-16)
## ``identity-file-torn-accepted``            an empty or malformed identity
##                                            file reads as nothing recorded
##                                            (decision 178)
## ``uninstall-records-dir-unbound``          uninstall uses the records
##                                            directory without its recorded
##                                            identity (decision 178)
## ``verify-first-use-silent``                verify records the identity at
##                                            first use without saying so
## ``record-read-blocking``                   a record is opened without
##                                            O_NONBLOCK: a FIFO hangs it
## ``record-read-unbounded``                  a record is read whole, with
##                                            no size cap
## ``operator-read-blocking``                 verify-discard-record reads its
##                                            path with a blocking, unbounded
##                                            read
## ``token-cleared-before-anchors``           bootstrap clears a stale token
##                                            before it validates the trust
##                                            anchors (decision 178)
## ``corrupt-check-after-gate``               the stop on a corrupt record of
##                                            a pre-bootstrap input comes
##                                            after the store-evidence gate
##                                            (decision 166)
## ``sink-config-removed-in-step-4``          the Evidence sink's
##                                            configuration and CA go with
##                                            the other /etc objects
##                                            (decision 56)
## ``state-removed-after-root-failure``       the state goes although
##                                            /etc/repro, a key or the
##                                            secrets ramfs failed
## ``ship-ok-without-sink-configuration``     uninstall reads a missing sink
##                                            configuration as "nothing to
##                                            wait for" though records are
##                                            queued, so a re-run discards
##                                            them without a signed record
## ``evidence-reported-removed-unchecked``    a store evidence entry is
##                                            reported removed although its
##                                            removal failed, and the
##                                            uninstall goes on to the keys
## ``finish-trusts-kept-list``                finishDiscard counts a listed
##                                            object as kept without
##                                            --keep-store
## ``discard-completion-skips-sync``          the completion is written
##                                            without making the removal
##                                            durable (decision 112)
## ``intent-overwrites-existing``             a discard record is written
##                                            over one of the same name
## ``discard-completion-sync-error-swallowed`` a completion record whose
##                                            directory sync failed is not
##                                            reported
## ``verify-accepts-missing-key``             verify-discard-record verifies
##                                            without --key (round 6)
## ``sim-skips-stop``                         the simulator's TLS smoke pass
##                                            never stops its peers
##                                            (round 6)
## ``stale-helper-accepted``                  a test's helper binary is used
##                                            however old it is
##                                            (``repro_test_support/
##                                            fresh_binary``; round 4)
## ``uninstall-skips-pending-check``          uninstall does not refuse over
##                                            a pending switch marker (spec
##                                            §6.4 step 0)
## ``egress-control-not-sent``                the fetch sends no DET-AO-3
##                                            control datagram (DET-4)
## ``manifest-control-skipped``               the tick never runs DET-AO-1's
##                                            control (DET-4)
## ``hook-control-skipped``                   the apt hook never runs
##                                            DET-AO-6's control (DET-4)
## ``check-ignores-controls``                 the off-host check never
##                                            judges a positive control
##                                            (DET-4)
## ``operator-apply-unpinned``                an operator digest on an agent
##                                            apply exempts it from
##                                            ``agentApplyRefusal`` without
##                                            the reviewed plan's pin
##                                            (spec §10.1)
## ``operator-plan-writes``                   ``--operator-plan`` registers
##                                            the agent's state directory
##                                            with the add-on
## ``operator-apply-skips-digest-check``      ``--operator-apply`` never
##                                            compares the plan digest it
##                                            was given with the plan
## ``repro-root-plain-dir-on-btrfs``          bootstrap creates ``/repro`` as
##                                            a plain directory on a btrfs
##                                            root, so a snapshot of ``/``
##                                            carries the store (§5.1)
## ``uninstall-keeps-repro-subvolume``        uninstall leaves the ``/repro``
##                                            subvolume of a btrfs root in
##                                            place (a negative control)
## ``arch-apply-skips-deb-closure-check``     the apply does not refuse an
##                                            ``aptClosureLock`` on a pacman
##                                            host itself
## ``arch-realisation-accepts-deb-closure``   the engine's ``add-on-arch``
##                                            realisation accepts an
##                                            ``aptClosureLock`` (an engine
##                                            mutation: the Nix package
##                                            built with it)
## ``observer-ignores-backup``                the pacman collision driver
##                                            reads no ``%BACKUP%``
##                                            section, so every backup file
##                                            looks like an ordinary package
##                                            file and a ``takeOver`` is
##                                            refused
## ``takeover-restores-recorded-bytes``       removal and uninstall of a
##                                            ``takeOver`` always restore the
##                                            bytes recorded at take-over,
##                                            whatever ``%BACKUP%`` now holds
##                                            (spec §4.3.1's rule ignored)
## ``takeover-skips-write-recheck``           a switch carries out a
##                                            ``takeOver`` undo as planned,
##                                            without deciding it again
##                                            before the restore
## ``takeover-replay-refuses``                a revert or replay refuses a
##                                            ``takeOver`` removal it cannot
##                                            carry out instead of keeping
##                                            the path, owned
## ``omarchy-path-set-empty``                 the Omarchy path set is read
##                                            as empty: preflight records no
##                                            path, and no plan refuses a
##                                            prefix, file or unit Omarchy's
##                                            scripts write
## ``snapshot-cleanup-number``                the switch's root snapshot is
##                                            created with
##                                            ``--cleanup-algorithm number``,
##                                            so snapper's (and every
##                                            ``omarchy update``'s) ``cleanup
##                                            number`` can delete it
## ``snapshot-sweep-ignores-retention``       the orphan sweep reads no
##                                            store roots, so it treats
##                                            only the current and previous
##                                            generation as retained
## ``uninstall-keeps-snapshots``              uninstall deletes none of the
##                                            add-on's snapper snapshots
## ``snapshot-sweep-ignores-revert-marker``  a pending revert's marker
##                                            owns only its own snapshot,
##                                            not the failed attempt's it
##                                            reverts
## ``recovery-skips-snapshot-sweep``          a recovery runs no orphan
##                                            sweep of the root snapshots
## ``network-skips-arping-probe``             the duplicate-address probe
##                                            answers "free" without
##                                            sending one (AR5, G49)
## ``network-manager-by-config-files``        any manager state passes, as
##                                            if files decided it
## ``network-undeclarable-accepted``          a gateway, DHCP, a parent
##                                            setting or a global DNS item
##                                            is let through the plan
## ``network-link-name-in-use-accepted``      a link name the host uses is
##                                            not refused
## ``network-host-address-accepted``          an address the host holds is
##                                            not refused
## ``guard-skips-arm``                        no guard timer is armed and
##                                            the arm reports success
##                                            (AR5's falsifier, G47)
## ``guard-disarms-on-success``               the guard disarms as soon as
##                                            the switch reports success,
##                                            without the invariants or a
##                                            new SSH session (AR5's
##                                            falsifier, G47)
## ``recovery-replays-armed``                 recovery replays an ``armed``
##                                            network marker instead of
##                                            reverting it (AR5's
##                                            falsifier, G48)
## ``guard-ignores-default-route``            the default-route invariant
##                                            is not checked
## ``guard-trusts-syslog-identifier``         the SSH evidence is read by
##                                            ``SYSLOG_IDENTIFIER``, so
##                                            ``logger -t sshd`` counts
## ``guard-confirm-any-session``              ``confirm`` counts from a
##                                            session created before the
##                                            switch
## ``guard-accepts-own-address``             an SSH session or a confirm
##                                            from an address the host
##                                            holds itself counts (T55)
## ``refused-switch-leaves-units-stopped``    a switch refused before its
##                                            flip does not start again
##                                            the units step 2 stopped
##                                            cleanly (AR5's control (q))
## ``snapshot-timeout-drops-record``          a ``snapper create`` that
##                                            timed out loses its record,
##                                            like one that failed, and a
##                                            sweep drops a record whose
##                                            snapshot has not come yet, so
##                                            a snapshot snapperd still
##                                            makes is found by no sweep
## ``retention-verb-skips-host-lock``         ``repro system addon
##                                            retention`` releases store
##                                            roots and deletes snapshots
##                                            without the host apply lock
## ``apply-sweeps-per-layer``                 the recovery an apply's
##                                            pending check runs, that
##                                            check and the apply each run
##                                            the orphan sweep, as before
##                                            they were made to run it once
## ``self-revert-keeps-snapshot``             a switch that reverts itself
##                                            leaves the failed attempt's
##                                            root snapshot in place
## ``evidence-seq-not-assigned``              a root writer ships its
##                                            record without a host
##                                            evidence number (G57)
## ``evidence-seq-unsigned``                  the number is signed over
##                                            other bytes than its
##                                            statement (G57)
## ``evidence-counter-unlocked``              writers number without the
##                                            counter's lock (G57)
## ``evidence-counter-restarts``              a counter that is empty or
##                                            not a number restarts the
##                                            sequence at 1 (G57)
## ``tick-without-seq-last``                  a tick heartbeat carries no
##                                            ``evidenceSeqLast`` (G57)
## ``harvest-leaves-unnumbered``              the privileged harvest moves
##                                            the egress check's and the
##                                            earlier outbox's entries
##                                            unnumbered (G57)
## ``evidence-gap-not-detected``              the off-host check ignores a
##                                            missing number (DET-AO-11)
## ``evidence-seq-reuse-not-detected``        the check ignores a number
##                                            two different records carry
##                                            (DET-AO-11)
## ``evidence-seq-forgery-accepted``          the check takes a number
##                                            without verifying its
##                                            signature (DET-AO-11)
## ``evidence-seq-unnumbered-ignored``        the check ignores an
##                                            unnumbered record from a
##                                            numbered host (DET-AO-11)
## ``evidence-seq-one-alert-per-kind``        the check raises one gap and
##                                            one unnumbered alert per host
##                                            and kind, so acknowledging it
##                                            hides later ones (DET-AO-11)
## ``evidence-seq-bound-from-shipper``        the check's bound takes the
##                                            shipping unit's reported
##                                            heartbeat interval uncapped
##                                            (DET-AO-11)
## ``evidence-seq-mark-ignored``             the check ignores a host's
##                                            ``numbered@`` mark: a host
##                                            none of whose records is
##                                            numbered is not judged, and
##                                            the start is 1 or the lowest
##                                            retained (DET-AO-11, F4)
## ``evidence-seq-retention-store-wide``      for a marked host, any
##                                            retention in the store makes
##                                            the lowest number received
##                                            the start (DET-AO-11, F5)
## ``update-hosts-renumbers``                 ``--update-hosts`` rewrites a
##                                            host's ``numbered@`` mark to
##                                            the lowest number the store
##                                            holds now (DET-AO-11)
## ``floor-recovery-unverified``              a lost sequence floor is
##                                            re-established from the
##                                            sink's export without checking
##                                            its record's signature (G58)
## ``floor-recovery-lowers-floor``            re-establishing a floor
##                                            writes the recovered value
##                                            over a higher floor (G58)
## ``bootstrap-skips-floor``                  bootstrap writes no floor for
##                                            the target the agent is
##                                            enrolled for (G58)
## ``harvest-numbers-any-detector``           the privileged harvest numbers
##                                            and signs whatever a source
##                                            holds, whichever detector
##                                            wrote it (G57, G58)
## ``floor-carrier-harvested-accepted``       a floor is taken from a tick
##                                            heartbeat the harvest numbered
##                                            (G58)
## ``floor-regression-ignored``               the off-host check ignores a
##                                            tick reporting a lower floor
##                                            than an earlier one (G58)
## ``floor-initial-overwrites``               ``floor-recover --initial``
##                                            writes 0 over a floor that is
##                                            there (G58)
## ``evidence-counter-mode-unchecked``        a counter writable by its
##                                            group or others still assigns
##                                            numbers (G57)
## ``evidence-seq-empty-complete``            a marked host from which no
##                                            number was received reads
##                                            ``complete`` (DET-AO-11)
## ``fingerprint-diff-ignores-exclusions``    `fingerprint diff` compares
##                                            fingerprints whose exclusion
##                                            sets differ (decision 205)
## ``normalise-exclusions-one-side``          --normalise-exclusions applies
##                                            one side's set to one side
## ``exclusion-digest-omits-sysctl-keys``     the exclusion digest leaves out
##                                            the volatile sysctl keys
## ``launcher-link-kept-without-tools``      a switch to a generation with
##                                            no linux.addOnTool leaves the
##                                            launcher link (decision 204)
## ``handback-keeps-legacy-first-touch``     a migration's adoptions keep
##                                            the legacy agent's writes as
##                                            first touch (decision 203)
## ``agent-enrol-accepts-downgrade``          agent-enrol inherits a floor
##                                            below a committed sequence
##                                            (decision 210)
## ``handback-keeps-legacy-sysctl``           a migration's adopted kernel
##                                            parameter keeps the legacy
##                                            agent's value as its first
##                                            touch (decision 203)
## ``launcher-link-blocks-tool-dir``          the launcher link keeps the
##                                            addOnTool directory, and its
##                                            ledger record, after the last
##                                            tool left (decision 204)
## ``rollback-pauses-after-commit``           a local rollback writes the
##                                            agents' pause markers after
##                                            its generation commits, not
##                                            before it (spec §9.3, A18)
## ``engine-tick-pause-check-unlocked``       the full engine's agent tick
##                                            reads its pause marker
##                                            without the host apply lock,
##                                            taking it only at its apply
##                                            (spec §9.3, A18)
## ``adopt-accepts-drift-flags``              ``repro system adopt``
##                                            declares ``--reconcile-drift``
##                                            and ``--accept-drift`` again
##                                            and passes them to the apply,
##                                            which converges an unowned
##                                            account instead of adopting it
##                                            (spec §11.2, A18)
## ``adopt-converges-held-accounts``          an adopt of one address
##                                            converges an account of the
##                                            current generation the ledger
##                                            owns other than declared (an
##                                            earlier adoption) instead of
##                                            holding it (spec §11.2 step 3)
## ``adopt-replay-converges-held-file``       the replay of an interrupted
##                                            adopt (no adopt addresses of
##                                            its own) converges a file an
##                                            earlier adopt claimed instead
##                                            of holding it: the file hold
##                                            reads the options' addresses,
##                                            not the plan's (spec §11.2
##                                            step 3)
## ``deb-copy-skips-lock-check``              a ``.deb`` copy read from the
##                                            fleet's binary cache is used
##                                            without checking its size and
##                                            SHA-256 against the lock
##                                            (``apt_deb_copy``, spec §8.3
##                                            item 1, A18)
## ``deb-copy-skips-hash-check``              a ``.deb`` copy whose size
##                                            matches the lock is used
##                                            without comparing its SHA-256
##                                            (``apt_deb_copy``, A18)
## ``deb-copy-predictable-scratch``           a ``.deb`` copy is extracted
##                                            into ``<dest>.copy-extract``,
##                                            removing what is there first
##                                            (``apt_deb_copy``, A18)
## ``bcache-pins-unresolved``                 the binary cache's soft-cap
##                                            sweep compares the pin list
##                                            as read with payload digests,
##                                            so a pinned entry key keeps
##                                            no payload
##                                            (``repro_binary_cache_server``,
##                                            spec §8.3 item 1, A18)
## ``bcache-skips-soft-cap``                  the binary cache never sweeps
##                                            back under its soft cap after
##                                            a publish
##                                            (``repro_binary_cache_server``,
##                                            A18)
## ``bcache-pins-skip-deps``                  a pinned entry key keeps its
##                                            own payloads but not the
##                                            entries its ``depReferences``
##                                            name
##                                            (``repro_binary_cache_server``,
##                                            A18)
## ``deb-copy-pin-lock-visible``              ``--pin-list`` locks its merge
##                                            on ``<list>.lock``, which the
##                                            cache reads as a pin list in
##                                            its pin directory
##                                            (``apt_deb_copy``, A18)
## ``firewall-own-table``                     the firewall class loads a
##                                            standalone ``inet repro`` table
##                                            with ``nft`` and leaves
##                                            ``/etc/nftables.conf`` alone, so
##                                            ``nftables.service``'s reload
##                                            deletes it (spec §4.1, A18
##                                            deliverable 4;
##                                            t_addon_firewall_class,
##                                            e2e_addon_firewall_class)
## ``firewall-skips-validation``              the rendered ruleset is written
##                                            without the manager's parser
##                                            (``nft -c -f``) judging it first
## ``firewall-guesses-manager``               a host running two firewall
##                                            managers gets the first found
##                                            instead of a refusal
## ``firewall-agent-admits``                  a deploy-agent apply carries
##                                            ``linux.firewallRule`` and the
##                                            class's files (§13 decision 6)
## ``firewall-reloads-before-restore``        step 6 has the firewall
##                                            manager reload before a removed
##                                            carrier's preserved bytes are
##                                            back, loading the add-on's
##                                            rules again
## =========================================  ==============================

# The deploy agent's own mutations (``repro_deploy_agent/agent_mutations``)
# share this switch; a static add-on build accepts their names too.
from repro_deploy_agent/agent_mutations import KnownAgentMutations

const
  AddonMutation* {.strdefine: "reproAddonMutation".} = ""
  KnownAddonMutations* = ["uninstall-skips-diversion-removal",
                          # DET-4's scheduled positive controls (spec
                          # §10.4 "Scheduled positive controls").
                          "egress-control-not-sent",
                          "manifest-control-skipped",
                          "hook-control-skipped", "check-ignores-controls",
                          # The host's evidence sequence (spec §10.4,
                          # threat model G57, DET-AO-11; milestone A19):
                          # t_addon_evidence_sequence.
                          "evidence-seq-not-assigned",
                          "evidence-seq-unsigned",
                          "evidence-counter-unlocked",
                          "evidence-counter-restarts",
                          "tick-without-seq-last",
                          "harvest-leaves-unnumbered",
                          "evidence-gap-not-detected",
                          "evidence-seq-reuse-not-detected",
                          "evidence-seq-forgery-accepted",
                          "evidence-seq-unnumbered-ignored",
                          "evidence-seq-one-alert-per-kind",
                          "evidence-seq-bound-from-shipper",
                          "evidence-seq-mark-ignored",
                          "evidence-seq-retention-store-wide",
                          "update-hosts-renumbers",
                          # The lost sequence floor (spec §9.1, threat
                          # model T2, G58; milestone A19):
                          # t_addon_floor_missing. The agent's own
                          # ``floor-missing-reads-as-zero`` is in
                          # ``KnownAgentMutations``.
                          "floor-recovery-unverified",
                          "floor-recovery-lowers-floor",
                          "bootstrap-skips-floor",
                          # The split agent's fetch unit with a lost floor
                          # (spec §9.1, threat model T2): t_addon_floor_
                          # missing, e2e_addon_lost_floor_refuses_older_
                          # manifest.
                          "agent-fetch-ignores-floor-gate",
                          # The review of both (G57, G58): what the harvest
                          # may number, the floor's carriers and regression,
                          # the initial floor, the counter's mode, and the
                          # status of an empty marked stream.
                          "harvest-numbers-any-detector",
                          "floor-carrier-harvested-accepted",
                          "floor-regression-ignored",
                          "floor-initial-overwrites",
                          "evidence-counter-mode-unchecked",
                          "evidence-seq-empty-complete",
                          # Not a falsifier: a failure injected once
                          # (while /var/tmp/repro-addon-fail-before-ledger
                          # exists) after the flip and before the ledger
                          # is written, so a gate drives the automatic
                          # revert of a switch whose ledger copy still
                          # describes the previous generation.
                          "switch-fails-before-ledger",
                          "bootstrap-installs-jq", "preflight-writes",
                          "recipient-key-0644", "provisions-publisher-key",
                          # A16 (e2e_addon_zero_touch_image_synthesis_boots_
                          # converged): an image assembly that leaves the
                          # ledger, or an apt closure's store prefix, out of
                          # the image (image_assemble.runImageAssembly).
                          "image-omits-gen0-ledger", "image-omits-store-closure",
                          "image-bakes-recipient-key",
                          "image-keeps-first-boot-state",
                          "image-keeps-random-seed",
                          "anywhere-digest-omits-profile",
                          "anywhere-probe-leaves-files",
                          "apply-skips-kind-check",
                          "uninstall-discards-state-on-drift",
                          "uninstall-discards-state-after-failed-store-removal",
                          "observer-never-package-owned",
                          "observer-checks-path-text-only",
                          "exclusive-as-plain-restart",
                          "sysctl-in-apply-namespace",
                          "exclusive-exited-by-top-level-procs",
                          "plan-id-omits-unit-state",
                          "partof-not-propagated",
                          "trigger-not-paused",
                          "idle-unit-triggers-left-paused",
                          "removed-exclusive-stop-unconfirmed",
                          "unmanaged-predecessor-not-refused",
                          "exclusive-planned-by-active-state",
                          "path-based-write-follows-links",
                          "scope-accepts-unnormalised-paths",
                          "reassert-required-by-boot",
                          "reassert-skips-recovery",
                          "pause-before-write",
                          "pause-before-write-no-recheck",
                          "install-targets-ignore-alias-also",
                          "addon-target-in-boot-order",
                          "current-remove-then-create",
                          "nofollow-write-skips-fsync",
                          "refused-recovery-forgets-marker",
                          "secrets-after-recovery",
                          "kept-units-still-stopped",
                          "apply-prints-reviewed-plan",
                          "upholder-not-planned",
                          "secrets-on-disk",
                          "secrets-on-tmpfs",
                          "secrets-single-retained-envelope",
                          "credentials-not-planned",
                          "rotation-not-reconciled",
                          "secrets-plaintext-swappable",
                          # Milestone A12: the parity gate's falsifying build.
                          "addon-unit-renders-differently",
                          "retargeted-address-accepted",
                          # Read by repro_profile_compile's adapter_system.
                          "activity-edges-unselected",
                          "secrets-plaintext-unlocked",
                          "replay-reverts-on-secrets",
                          "retirement-not-resumed",
                          "recipient-key-mode-unchecked",
                          "secrets-write-then-narrow",
                          "rotation-keeps-old-key",
                          "apt-hook-without-timeout",
                          "apt-hook-without-exit0",
                          "base-coupling-unflagged",
                          "base-matrix-unchecked",
                          "package-owner-absorbed",
                          "hook-ignores-vendor-units",
                          # Read by repro_dsl_stdlib's apt_closure.nim, which
                          # cannot import this module; listed so a static
                          # build accepts them.
                          "apt-closure-unrecorded",
                          "apt-deb-reader-follows-symlinks",
                          # G38: the switch roots its units' closures.
                          "closure-prefixes-unrooted",
                          "apt-deb-reader-reads-whole-file",
                          # Milestone A8 (``agent_split``, ``generation0``,
                          # ``addon_apply``): each gate's falsifying build.
                          "floor-ignored",
                          "agent-apply-skips-recheck",
                          "agent-allows-management-path",
                          "agent-apply-has-network",
                          "agent-fetch-unrestricted-egress",
                          "agent-floor-in-fetch-state",
                          "agent-compiles-in-apply",
                          "agent-rereads-staging",
                          "agent-substitutes-untrusted",
                          "agent-extract-follows-links",
                          "agent-install-copies-undeclared",
                          "agent-install-trusts-cwd",
                          "agent-dns-via-resolved",
                          "agent-management-path-names-only",
                          "agent-management-path-ignores-unit-names",
                          "agent-management-path-ignores-install-alias",
                          "agent-management-path-ignores-templates",
                          "agent-staging-open-blocks",
                          "agent-staging-reads-whole-file",
                          "floor-only-on-confirm",
                          # Milestone A5: the confirm-or-revert gate's
                          # timing falsifier.
                          "confirm-overruns-deadline",
                          # §7.9: the cross prefix's glibc check.
                          "cross-prefix-glibc-unchecked",
                          # A8 review M5: agent-repin's falsifier.
                          "agent-repin-keeps-allow-list",
                          # Read by repro_profile_compile (compile.nim), which
                          # cannot import this module: decision 31's refusal of
                          # a compile that resolves no C compiler.
                          "profile-cc-unresolved-unrefused",
                          # Read by repro_dsl_stdlib's apt_closure.nim: the
                          # legacy adoption without its verification.
                          "apt-closure-adopts-unverified",
                          # A8 round 3: drop-ins judged by exact name only.
                          "agent-management-path-ignores-dropin-prefixes",
                          # A8 round 4: the instance-form and alias-derived
                          # drop-in directories, and decision 37's slices.
                          "agent-management-path-dropin-ignores-instance-forms",
                          "agent-management-path-dropin-ignores-unit-aliases",
                          "agent-management-path-allows-login-slices",
                          "agent-management-path-allows-session-units",
                          # A8 round 5: tmpfiles lines held to the class and
                          # the management path; unit names fail closed.
                          "tmpfiles-scope-unchecked",
                          "agent-management-path-ignores-tmpfiles",
                          "agent-management-path-names-fail-open",
                          # A12 review finding 12: an add-on agent applies
                          # a pin compiled for no selection or for `full`.
                          "addon-agent-accepts-full-pin",
                          # A12 review finding 1: a full host's apply
                          # restarts only what this run materialised.
                          "full-host-restart-forgets-pending",
                          # A12 review finding 6: the full host's boot
                          # secrets step writes without the locks.
                          "full-host-boot-secrets-unlocked",
                          # A12 review finding 12: a unit may run from a
                          # prefix its host does not realise.
                          "unit-prefix-unchecked",
                          # A12 round-2 review: the round-1 check, which
                          # read unit bodies only.
                          "unit-prefix-bodies-only",
                          # A12 round-2 review: a consumer that failed for
                          # want of its secrets is try-restarted (left
                          # failed) once they are back.
                          "failed-consumer-left-failed",
                          # A9 (confinement): the apply unit without
                          # ProtectSystem=strict (t_addon_units_meet_
                          # confinement_floor); the store bind not read-only
                          # and the flip not re-checking the store
                          # (e2e_addon_store_is_read_only_to_everything_else);
                          # CAP_NET_ADMIN in the apply unit's bounding set
                          # (t_addon_agent_apply_unit_lacks_cap_net_admin);
                          # the re-assert unit with a network
                          # (e2e_addon_reassert_unit_has_no_network); the
                          # serviceFloor without its exec confinement or
                          # without MemoryDenyWriteExecute
                          # (e2e_addon_service_cannot_exec_outside_closure).
                          "apply-unit-without-protect-system",
                          "store-mount-writable",
                          "flip-skips-store-recheck",
                          "agent-apply-has-cap-net-admin",
                          "reassert-has-network",
                          "floor-without-noexec",
                          "floor-without-mdwe",
                          # A9 review: memfd_create left allowed (the
                          # exec gate's memfd step); stored generations
                          # parsed under today's floor default (the
                          # upgrade gate); drop-ins of floored units not
                          # judged (t_addon_service_floor); the root units'
                          # filter without @mount and @chown (the syscall
                          # trace gate).
                          "floor-allows-memfd",
                          "stored-profile-floored",
                          "floor-ignores-drop-ins",
                          "privileged-filter-without-mount-chown",
                          # A9 review round 2 (each the round-1 behaviour
                          # its finding names):
                          "floor-private-mounts-exec",
                          "floor-allows-sysv-shm",
                          "floor-proc-writable",
                          "floor-paths-unnormalised",
                          "floor-allows-images",
                          "floor-ignores-prefix-dropins",
                          # the dashed prefix of an instance built
                          # without its instance (foo-.service, never
                          # foo-@x.service, for foo-bar@x.service), at
                          # parse time and in the scan of foreign drop-ins.
                          "dropins-skip-instance-prefix",
                          "stored-floor-unversioned",
                          "floor-change-by-ledger-bytes",
                          "replay-forgets-stored-target",
                          "recheck-skips-dropin-prefixes",
                          "trace-attributes-by-window",
                          # A9 review round 3: the static half off (the
                          # effective-unit check alone), both halves off,
                          # and each point fix's round-2 behaviour.
                          "floor-static-r3-disabled",
                          "floor-unchecked",
                          "effective-check-skipped",
                          "stored-floor-guess",
                          "floor-change-ignores-exceptions",
                          "store-objects-by-string",
                          "trace-sampler-blind",
                          "template-observed-by-name",
                          # A9 review round 4.
                          "exception-lifts-root",
                          "instance-dropin-needs-provider",
                          "dropins-from-the-distribution-trusted",
                          "properties-not-default-denied",
                          "unnamed-instances-unchecked",
                          "floor-start-unheld",
                          # A9 review round 5.
                          "floor-round5-static-off",
                          "inert-families-by-pattern",
                          "privileged-groups-by-name",
                          "environment-files-trusted",
                          "activators-unchecked",
                          "start-hold-removes-directory",
                          "stale-start-holds-kept",
                          # A9 review round 6.
                          "dynamic-user-trusted",
                          "show-last-line-only",
                          "absent-property-passes",
                          "file-only-settings-unread",
                          "read-only-binds-unjudged",
                          "state-targets-allowed",
                          "activator-options-unchecked",
                          "environment-file-links-unchecked",
                          "environment-file-links-refused",
                          # A9 review round 7: the start hold a unit can
                          # satisfy; manager-created paths in the add-on's
                          # trees; a unix listener anywhere under /run;
                          # round 5's socket key list; the round-6
                          # direct-only state rule; EnvironmentFile= by
                          # owner and mode; a bind source by string prefix;
                          # the effective half without the parse-time rules;
                          # the profile's own memberships ignored; an
                          # activator's reported properties unjudged; a
                          # printed file-judged setting trusted.
                          "hold-path-creatable",
                          "manager-paths-unchecked",
                          "listeners-anywhere-under-run",
                          "socket-options-by-list",
                          "state-routes-direct-only",
                          "environment-files-by-mode",
                          "bind-sources-by-prefix",
                          "effective-skips-parse-rules",
                          "profile-memberships-ignored",
                          "activator-show-unjudged",
                          "printed-file-settings-trusted",
                          # §13 decision 50 (amended): an adopted
                          # EnvironmentFile= accepted whatever its bytes.
                          "adopted-files-unverified",
                          # spec §4.3: an owned file that drifted cannot be
                          # adopted again (the row before decision 50's
                          # amendment).
                          "owned-drift-not-adoptable",
                          # getent errors read as "no such account".
                          "getent-errors-as-absent",
                          # §13 decision 55: Conflicts= naming a unit the
                          # profile does not define, accepted.
                          "conflicts-unchecked",
                          # A9 review round 8: a *Directory= by its leaf
                          # only; owned store objects falling back to the
                          # unit's own references; a reached profile unit's
                          # Conflicts= unjudged.
                          "directory-names-unchecked",
                          "owned-objects-fall-back",
                          "reached-conflicts-unchecked",
                          # A9 review round 9 (§13 decision 57): a unit
                          # named after a base tree; an existing tree not
                          # created for the unit; the record of the unit's
                          # own directories ignored.
                          "base-tree-names-allowed",
                          "existing-trees-allowed",
                          "created-dirs-ignored",
                          # the effective reach ending at units the
                          # generation does not install; the parse-rule
                          # rerun reported beside the dedicated rule.
                          "reach-stops-at-base-units",
                          "rerun-not-suppressed",
                          # an own secret EnvironmentFile= read in the
                          # switch's own mount namespace, not PID 1's.
                          "secrets-read-in-own-namespace",
                          # shutdown.target and umount.target, which
                          # systemd adds itself, judged as the unit's own.
                          "implicit-conflicts-refused",
                          # an EnvironmentFile= in a writable place judged
                          # again by where it resolves (two rules, one
                          # refusal).
                          "writable-env-judged-twice",
                          # A9 review round 10 (§13 decisions 67-70):
                          # ownership as provenance; the record keyed by
                          # path alone; the record taken after the whole
                          # start step; a unit named after a base tree
                          # refused only through a directory; a longer
                          # name taken as the unit's own; the activator's
                          # reached units unchecked; refusal lines with no
                          # rule tag, and a gate that skips them.
                          "ownership-as-provenance",
                          "created-dirs-by-path",
                          "created-dirs-per-step",
                          "base-tree-units-by-directory",
                          "own-names-by-prefix",
                          "activator-reach-unchecked",
                          "refusal-lines-untagged",
                          "untagged-lines-skipped",
                          # a directory the unit's own restart made
                          # again not recorded again.
                          "created-dirs-not-rerecorded",
                          # §13 decision 71, one per condition: a
                          # directory not recorded for the unit, one not
                          # exactly declared, one systemd's state does not
                          # show it made, each taken as made again.
                          "recreated-unrecorded-accepted",
                          "recreated-any-path",
                          "recreated-systemd-unchecked",
                          # a directory decision 71 accepted, then made
                          # again by the same switch, not recorded again.
                          "accepted-not-rerecorded",
                          # §13 decision 72, the one-time migration:
                          # it runs again over an existing record; it
                          # takes a directory not exactly declared; a
                          # corrupt record counts as absent; it takes a
                          # unit the committed generation did not install.
                          "migration-reruns",
                          "migration-any-path",
                          "corrupt-record-as-absent",
                          "migration-any-unit",
                          # A9 review round 11 (§13 decisions 76-78):
                          # the birth time left out of a directory's
                          # identity; condition 3 read from ownership or
                          # ctime; a template's instances not sharing; an
                          # acceptance or a migration made unlogged; a
                          # migration over a generation an engine with
                          # the record wrote; one reading systemd's view;
                          # a no-op try-restart recorded as a start; an
                          # activator's listener named for the socket, or
                          # one named after a base tree, or one on an
                          # existing path.
                          "identity-without-btime",
                          "recreated-by-ctime-or-owner",
                          "instances-not-shared",
                          "unlogged-acceptance",
                          "unlogged-migration",
                          "migration-ignores-engine",
                          "migration-reads-systemd",
                          "record-after-noop-restart",
                          "listener-named-for-socket",
                          "base-tree-activators-allowed",
                          "existing-listeners-allowed",
                          # a unit a dependency started during the
                          # switch never recorded.
                          "dependency-starts-unrecorded",
                          # a directory taken as systemd's while its
                          # unit is not running; a birth time compared
                          # with the invocation's start more precisely
                          # than the file system stamps it.
                          "recreated-while-stopped",
                          # A9 round 12: a restart's InvocationID not
                          # compared; the 100 ms window dropped; the run
                          # read in two calls; a template judged by the
                          # instance checked, not the one that ran; the
                          # migration without listeners; a statx error
                          # read as absent; the birth time not compared;
                          # a listener below a directory its service can
                          # write.
                          "recreated-same-invocation", "recreated-window-exact",
                          "view-two-calls", "observation-instance-judged-alone",
                          "migration-skips-listeners", "statx-errors-absent",
                          "same-identity-ignores-btime",
                          "listener-below-writable-allowed",
                          # a revert refused by its own floor check,
                          # leaving the host pending.
                          "revert-refuses-on-floor",
                          # the start step records a template's
                          # directory for its observation instance.
                          "start-step-records-first-unit",
                          # a template's remade directory judged without
                          # the instances the generation names, so a
                          # record naming its observation instance splits
                          # the names' verdicts; a directory refused for
                          # one name of a template accepted for a later
                          # one in the same check (issue 2026-11-13).
                          "template-instances-unjudged",
                          "template-refusal-forgotten",
                          # a template's remade directory recorded and
                          # logged once per name that accepted it; one a
                          # later name refused written anyway.
                          "template-acceptance-per-name",
                          "template-refused-written",
                          # a start in a switch leaves the recorded
                          # InvocationID of an unchanged directory as it
                          # was.
                          "record-keeps-old-invocation",
                          # a revert holds a refusal's subject even when
                          # the generation does not install it.
                          "revert-holds-any-subject",
                          # a revert's hold written to /run, so a
                          # reboot starts the held unit.
                          "revert-hold-runtime-only",
                          # a revert hold exempted from the loaded-file
                          # rules by its name, whatever it says.
                          "revert-hold-any-content",
                          # a unit whose revert hold a passing apply
                          # clears is left down.
                          "cleared-hold-not-started",
                          # a revert's hold is recorded in no ledger,
                          # so uninstall leaves it behind (issue
                          # 2026-11-14).
                          "revert-hold-unledgered",
                          # a replay forgets the hold directories its
                          # interrupted revert recorded, so they are left
                          # unclaimed.
                          "replayed-hold-dir-unclaimed",
                          # the staging directory of a revert's hold is
                          # not synced before its record says staged.
                          "revert-hold-staging-not-synced",
                          # a staged record whose directory is gone stays
                          # staged, so a later <unit>.d at that path is
                          # claimed.
                          "revert-hold-gone-dir-reclaimed",
                          # a revert-hold directory record that exists
                          # but cannot be read is taken as empty, and the
                          # next step rewrites it with only that step.
                          "revert-hold-record-unreadable-as-empty",
                          # uninstall removes only the holds a ledger
                          # names, not those of a revert that died before
                          # its ledger.
                          "uninstall-ignores-unledgered-holds",
                          # recovery starts a unit a revert holds and
                          # reports it started.
                          "recovery-starts-held-units",
                          # recovery starts the units that run only at
                          # boot (the boot-hold and boot-confirm units)
                          # at run time (§13 decision 196).
                          "recovery-starts-boot-only-units",
                          # a switch starts a unit that runs only at boot
                          # (the boot-hold or boot-confirm unit) when it
                          # adds or changes it (§13 decision 196).
                          "switch-starts-boot-only-units",
                          # recovery starts again a run-once oneshot unit
                          # that already succeeded this boot (§13
                          # decision 197).
                          "recovery-reruns-run-once-units",
                          # a passing switch that clears a revert hold
                          # removes its directory whenever it is left
                          # empty, an operator's too.
                          "revert-hold-clear-removes-any-dir",
                          # the record of a revert's hold directories is
                          # cleared when its ledger is written, not at
                          # its commit, so a replay after a crash in
                          # between leaves them unclaimed.
                          "revert-hold-dirs-cleared-at-ledger",
                          # a revert's hold is written unsynced, so a
                          # power loss brings it back empty and the held
                          # unit starts at boot.
                          "revert-hold-not-synced",
                          # a revert removes the start holds and reloads
                          # before its persistent hold is written, and
                          # reloads whether the write failed or not.
                          "revert-hold-written-after-release",
                          # a remade directory born any time after its
                          # run's start is accepted: no upper bound at
                          # the main process's start.
                          "recreated-no-upper-bound",
                          # a listener's covering places are those of
                          # the activated service alone, not of every
                          # unit sharing its stem.
                          "listener-writable-own-unit-only",
                          # an activator is classified, and judged, from
                          # its own unit file alone: a profile drop-in's
                          # Service= or Unit= is not read.
                          "activator-own-file-only",
                          # a systemd.systemTimer resource is not one of
                          # the profile's triggers, so it is never judged
                          # as an activator.
                          "activator-timer-resources-skipped",
                          # the listener migration reads a socket's
                          # Service= as written: an empty one resets it.
                          "migration-service-as-written",
                          # a floored service's systemd.systemTimer is not
                          # a root of the system-state reach check.
                          "reach-timer-resources-skipped",
                          # a listener's covering places are compared as
                          # spelled (/var/run is not /run, no link is
                          # resolved).
                          "listener-writable-by-spelling",
                          # a hold is written with writeFile, whose
                          # failure on a full file system goes unseen.
                          "hold-written-unchecked",
                          # a floored unit is not ordered after the boot
                          # re-assertion, so a reboot before recovery
                          # starts it with no hold.
                          "floored-not-after-reassert",
                          # a floored unit ordered before the boot
                          # re-assertion (or a unit it waits for) is
                          # accepted in both halves: an ordering cycle at
                          # every boot (spec §10.1, "A floored unit's own
                          # ordering").
                          "boot-ordering-cycles-allowed",
                          # decision 141's bound counts from the main
                          # process's start (ExecMainStartTimestamp).
                          "recreated-bound-from-main-start",
                          # a template's writable place is read only
                          # through its observation instance, its
                          # specifiers resolved for that instance.
                          "writable-specifier-resolved",
                          # a writable place whose first component is a
                          # specifier (%t/a9q/%i) is dropped, not counted
                          # as /.
                          "writable-leading-specifier-dropped",
                          # decision 156's bound ignores an automatic
                          # restart's delay: InactiveExitTimestamp alone.
                          "recreated-bound-from-inactive-exit-only",
                          # a revert leaves a held unit that runs running.
                          "revert-held-left-running",
                          # an activator gets no start hold and no boot
                          # hold.
                          "activators-unheld",
                          # the switch records a unit's directories as
                          # soon as its start returns, not once they
                          # exist.
                          "record-without-waiting",
                          # the boot-hold unit is ordered after
                          # sysinit.target, so activators start beside it.
                          "boot-hold-after-sysinit",
                          # a host bootstrapped by an earlier engine never
                          # gets generation 0's new objects.
                          "gen0-not-upgraded",
                          # a switch does not record its start holds for
                          # the boot-hold unit.
                          "boot-holds-unrecorded",
                          # a listener the switch's restart of its
                          # activator makes again keeps its stale record.
                          "restarted-listener-not-rerecorded",
                          # a restart's delay is read as the next one's.
                          "restart-delay-from-next",
                          # the restart window's lower bound stays at
                          # InactiveExitTimestamp.
                          "restart-lower-bound-from-inactive-exit",
                          # an activator ordered before the boot-hold
                          # unit passes the effective half.
                          "activator-boot-order-effective-unchecked",
                          # ... and the parse half.
                          "activator-boot-order-parse-unchecked",
                          # ... and both, in the rule the two halves
                          # share (service_floor.activatorBootOrderRefusal).
                          "activator-boot-order-unchecked",
                          # A9 review round 17: a revert or a rollback
                          # re-points the engine units backwards.
                          "repoint-backwards",
                          # the dynamic engine is installed as the units'.
                          "repoint-dynamic-engine",
                          # systemd's d, w, M and y time units unread.
                          "timespan-units-partial",
                          # the boot-hold unit is wanted, not required.
                          "boot-hold-wanted",
                          # an ordering cycle through the boot-hold unit
                          # passes the parse half / the effective half.
                          "boot-hold-cycle-parse-unchecked",
                          "boot-hold-cycle-effective-unchecked",
                          # an empty After=/Before= resets the list.
                          "deps-empty-resets",
                          # a template's instances a revert stops are not
                          # recorded.
                          "revert-stopped-instances-unrecorded",
                          # the record is cleared before step 7's starts.
                          "revert-stopped-cleared-early",
                          # uninstall stops the boot-hold unit, which stops
                          # sysinit.target and everything requiring it.
                          "uninstall-stops-boot-hold",
                          # a boot revert to a generation with a
                          # health-checked floored unit confirms inside the
                          # re-assertion (and times out).
                          "boot-confirm-revert-in-reassert",
                          # A9 review round 18: the re-point compares with the
                          # migrated own profile only (B1).
                          "repoint-migrated-only",
                          # a Wants=-pulled instance is restarted only when
                          # enabled (L1).
                          "revert-stopped-instances-by-enablement",
                          # the conservative boot hold holds essential
                          # activators (L2).
                          "conservative-hold-holds-essential",
                          # uninstall leaves a requires link naming the
                          # boot-hold unit (M1).
                          "uninstall-leaves-boot-hold-requires",
                          # verify does not report such a link (M1).
                          "verify-ignores-boot-hold-link",
                          # Conflicts=/PropagatesStopTo= naming the boot-hold
                          # unit pass (L4).
                          "boot-hold-stop-deps-unchecked",
                          # A9 review round 19: the re-point's stored text is
                          # the target's when an apply names one (B1).
                          "repoint-stored-from-target",
                          # an Accept=yes instance is told by TriggeredBy=
                          # alone, empty once it is collected (finding 2).
                          "accept-instances-by-triggered-by",
                          # the parse half skips the units the profile's
                          # drop-ins change (finding 3).
                          "boot-hold-dropins-unchecked",
                          # the effective half skips them (finding 3).
                          "boot-hold-dropins-effective-unchecked",
                          # the effective half skips every unit but the
                          # floored units and their activators (LOW).
                          "boot-hold-cycle-every-unit-skipped",
                          # Conflicts=/PropagatesStopTo= naming sysinit.target
                          # pass (L4).
                          "sysinit-stop-deps-unchecked",
                          # bootstrap accepts the dynamic engine (L7).
                          "bootstrap-accepts-dynamic",
                          # A9 review round 20: the boot-hold script exits at
                          # once on a pending marker with no record.
                          "boot-hold-record-absent-skips",
                          # a failed reload is logged and the unit succeeds.
                          "boot-hold-reload-failure-passes",
                          # each hold is written only after a slow step.
                          "boot-hold-holds-after-slow-step",
                          # the outer timeout wrapper is back, so an overrun
                          # succeeds.
                          "boot-hold-outer-timeout",
                          # the marker is written without a record.
                          "boot-hold-marker-without-record",
                          # the systemd.systemDropIn form is not counted, in
                          # the parse half and in the effective half (M-1).
                          "boot-hold-systemdropin-unchecked",
                          "boot-hold-systemdropin-effective-unchecked",
                          # a socket changed only by a drop-in is not read
                          # for Accept= (LOW).
                          "accept-dropin-only-sockets-skipped",
                          # the boot-hold unit's minimal hold is judged as a
                          # planted drop-in by the next check.
                          "boot-hold-minimal-hold-judged",
                          # A9 review round 21: ExecStart= carries ``-``
                          # again, so a kill or a failed exec succeeds.
                          "boot-hold-dash-prefix",
                          # the conservative branch ignores a failed
                          # ``ls`` and holds nothing.
                          "boot-hold-ls-failure-ignored",
                          # A9 review round 22: a line of the conservative
                          # list that cannot be written is hidden by the
                          # loop's last status.
                          "boot-hold-list-write-failure-ignored",
                          # the fetch unit drops MemoryDenyWriteExecute=.
                          "fetch-unit-without-mdwe",
                          # the record of none is written in two steps,
                          # leaving a window with a marker and no record.
                          "boot-hold-clear-record-two-step",
                          # the triggers are stopped before their holds are
                          # in the record.
                          "boot-hold-triggers-before-record",
                          # an EnvironmentFile= path is checked lexically,
                          # skipping the targets of symlinked directories.
                          "environment-file-traversal-lexical",
                          # what a revert stopped is not started again
                          # once its hold is cleared.
                          "revert-stopped-not-restarted",
                          # a host an earlier engine bootstrapped keeps
                          # its re-assert unit on that engine.
                          "reassert-not-repointed",
                          # the boot re-assertion replays and confirms
                          # a health-checked floored unit's switch itself.
                          "boot-confirm-in-reassert",
                          # a start hold is the add-on's by its name alone.
                          "start-hold-any-content",
                          # A13: a state backup or restore runs while a
                          # unit of the set may run.
                          "state-units-not-checked",
                          # A13: the backup does not hold the set's units,
                          # so one can start again before the conversion.
                          "state-units-not-held",
                          # A13: a restore reads an archive whose SHA-256
                          # it did not check against the manifest.
                          "state-archive-unchecked",
                          # A13: a restore renames a staged tree into place
                          # without checking its digest.
                          "state-restore-unverified",
                          # A13: an apply starts a unit whose carried state
                          # is not restored yet.
                          "apply-ignores-carried-state",
                          # A13: the import writes its skeleton on the host.
                          "import-writes-skeleton",
                          # A13 review: the falsifiers of the review's
                          # fixes (see the table above).
                          "pending-by-receipt-only",
                          "carried-reach-by-unit-name",
                          "owner-ids-unchecked",
                          "apply-ignores-hold",
                          "hold-runtime-only",
                          "hardlinks-unchecked",
                          "restore-leaves-staging",
                          "restore-writes-dense",
                          "keep-without-mount-requirement",
                          "import-copies-env-secret",
                          "restore-after-start",
                          "revert-refuses-restored",
                          # Milestone A11 (detection and capture). Read by
                          # repro_peer_cache/evidence.nim, which cannot
                          # import this module: the Evidence sink answers a
                          # list or a read from an appender (G34's gate).
                          "sink-credential-has-read-scope",
                          # The shipping unit deletes outbox entries before
                          # the sink acknowledged them (DET-6).
                          "ship-deletes-before-ack",
                          # The attestation is signed over other bytes than
                          # its statement (spec §10.5).
                          "attestation-unsigned",
                          # The statement presents itself as host
                          # attestation (spec §10.5's "never").
                          "attestation-claims-host",
                          # The off-host check: silence reported as idle
                          # (DET-5), attestations not compared (DET-AO-9),
                          # no lag alert (DET-AO-10).
                          "check-silence-as-idle",
                          "check-skips-attestation",
                          "lag-detector-disabled",
                          # A tick's outcome leaves no detection record.
                          "tick-records-no-detection",
                          # The shipping unit without its egress allow-list,
                          # and with the attestation and recipient keys
                          # visible to it.
                          "evidence-ship-unrestricted-egress",
                          "evidence-ship-sees-agent-keys",
                          # A13 review round 2.
                          "receipt-trusts-inode",
                          # A13 review round 3 item 11: the receipt
                          # written without its fsyncs (the hard-reset
                          # gate's receipt points).
                          "receipt-no-fsync",
                          # A13 review round 4 finding 1: the shared
                          # service-account resolver (repro_infra/
                          # service_account) takes the account as written.
                          "account-as-written",
                          # A13 review round 4, findings 2-5.
                          "reach-host-dropins-ignored",
                          "reach-timer-dropins-unread",
                          "reach-path-unit-paths-ignored",
                          "restore-requirement-by-manifest-only",
                          # A13 review round 5.
                          "reach-values-as-text",
                          "confined-without-nnp-or-groups",
                          "account-dynamic-name-from-stem",
                          "account-nss-unread",
                          "reach-alias-dropins-unread",
                          "reach-stale-generation-dropins-skipped",
                          "restore-requirement-skips-activated",
                          "restore-requirement-skips-dropin-targets",
                          "unit-lines-continue-as-text",
                          "exec-first-command-only",
                          "alias-chain-first-link-only",
                          "dependency-links-unread",
                          "requirement-name-not-reserved",
                          "privileged-daemons-unread",
                          "restore-requirement-skips-closure",
                          "addon-live-reach-skipped",
                          "infra-live-reach-skipped",
                          "adopt-without-profile",
                          "live-units-chosen-after-writes",
                          "optional-paths-ignored",
                          "post-reload-refusal-skipped",
                          # A13 review round 7.
                          "boot-closure-reads-generation-dropins",
                          "polkit-subject-rebind-trusted",
                          "polkit-disjunction-unread",
                          "guard-loose-operators-split",
                          "narrowed-live-set",
                          # A13 review round 8, §13 decision 135.
                          "template-live-by-name",
                          # §13 decision 136.
                          "start-holds-after-driver-writes",
                          # The every-switch check's call site (owner
                          # decision on the round-8 wiring issue).
                          "live-check-call-site-reverted",
                          # §13 decision 137: the planner's trigger edges.
                          "trigger-edges-omitted",
                          # A13 review round 9, §13 decisions 151-153.
                          "triggers-left-running",
                          "triggers-of-running-units-stopped",
                          # §13 decision 160.
                          "trigger-restart-failure-ignored",
                          "revert-starts-unstartable-trigger",
                          "recover-skips-triggers-after-marker",
                          "fired-from-driver-starts-only",
                          "fired-instance-unmapped",
                          "requirers-of-refused-released",
                          # A13 review round 10.
                          "trigger-repointing-ignored",
                          "left-alone-triggers-forgotten",
                          "template-trigger-instances-unlisted",
                          "live-check-triggers-in-memory",
                          "template-requirer-shown-by-name",
                          "unjudged-requirers-released",
                          "requirer-files-unread",
                          "post-reload-requirers-released",
                          # A13 review round 11.
                          "restart-success-by-exit-code",
                          # A13 review round 15.
                          "dropin-refusal-before-writes-skipped",
                          "secret-put-unjudged",
                          "secret-put-user-profile-only",
                          "retire-without-confirmed-restore",
                          "retire-leaves-requirements",
                          "retire-requirements-first",
                          "restore-requires-whole-set",
                          "self-named-link-read-as-alias",
                          "unit-own-link-unfollowed",
                          "restore-holds-sysinit",
                          "restore-removes-filled-placeholder",
                          "restore-unbounded",
                          "essential-restore-requirement-allowed",
                          # A13 review round 17.
                          "polkit-statement-in-expression-unread",
                          "polkit-regex-hides-return",
                          "polkit-property-name-as-keyword",
                          "polkit-block-no-progress",
                          "polkit-modern-syntax-read",
                          "polkit-es5-gate-unread",
                          "acls-unchecked",
                          "verify-skips-declared-attributes",
                          "addon-essential-requirement-allowed",
                          "dead-apply-dropin-refusal-skipped",
                          # A13 review round 14.
                          "interrupted-apply-unrecorded",
                          "trigger-targets-by-name",
                          "prefix-trigger-dropins-allowed",
                          "late-essential-report-dropped",
                          # A13 review round 13.
                          "restart-digest-counts-requirement",
                          "dead-template-instances-unrecorded",
                          "dead-judged-was-active-lost",
                          "host-trigger-dropins-unread",
                          "post-reload-essential-triggers-held",
                          "requirer-triggers-unheld",
                          "accept-socket-template-unmapped",
                          "trigger-unreadable-counted-started",
                          "unloadable-trigger-counted-removed",
                          "fixing-starts-dependant-of-failed-trigger",
                          "unit-names-unreadable-as-written",
                          "requirers-unreadable-skipped",
                          "template-aliases-unresolved",
                          # A13 review round 12.
                          "dead-apply-holds-lifted",
                          "recover-lifts-unit-holds",
                          "recover-keeps-trigger-holds",
                          "recover-starts-trigger-of-held-unit",
                          "alias-names-unresolved",
                          "judged-template-shown-by-name",
                          "essential-judged-units-held",
                          "essential-triggers-held",
                          "target-units-held",
                          "full-apply-fixing-skips-starts",
                          "full-apply-clears-with-errors",
                          "fixing-start-unreadable-skipped",
                          "boot-record-starts-block",
                          "boot-fixing-starts-block",
                          "empty-requires-resets",
                          "template-requirers-skipped",
                          "requirers-from-files-only",
                          "essential-requirers-held",
                          "dependants-do-not-block",
                          "fixing-switch-skips-starts",
                          "record-outside-host-lock",
                          "switch-ignores-restart-record",
                          "fixing-apply-refused",
                          "partial-fix-accepted",
                          "restart-record-after-held",
                          "dependants-started",
                          # §13 decision 154: one falsifier per spelling.
                          "trigger-key-blanks-unread",
                          "trigger-accept-unread",
                          "trigger-instance-unmapped",
                          "reissue-skips-targets",
                          "reissue-skips-sockets",
                          "reissue-skips-unit-state",
                          "reissue-skips-timers",
                          "refusal-holds-every-unit",
                          "shared-hold-lifted-by-passed-instance",
                          "trigger-fired-under-hold-not-started",
                          "plan-ignores-profile-digest",
                          # The conversion gate's falsifiers of three
                          # round-5 static readings: each with the full
                          # apply's live cross-check off too, which
                          # otherwise refuses the same probe (A13 review
                          # round 7).
                          "reach-values-as-text-without-live-check",
                          "reach-alias-dropins-unread-without-live-check",
                          "account-dynamic-name-from-stem-without-live-check",
                          "full-apply-keeps-undeclared-dropins",
                          "install-unit-reads-host-manifest",
                          "live-reach-unchecked",
                          "reach-ignores-privileged-commands",
                          "reach-dropin-judged-alone",
                          "reach-trigger-units-reach-nothing",
                          "backup-without-host-lock",
                          "restore-not-required-by-units",
                          # A13 review round 3.
                          "restore-unordered",
                          "restore-required-by-link",
                          "carried-check-not-under-lock",
                          "missing-manifest-allowed",
                          "reach-default-allow",
                          "reach-paths-as-text",
                          # A11 review: the full engine's deploy-agent tick
                          # on an add-on host leaves no record.
                          "engine-tick-unrecorded",
                          # Owner decision 2026-11-04 (DET-AO-3): the egress
                          # observer's table is never loaded.
                          "egress-observer-not-installed",
                          # Owner decision 2026-11-04 (evidence-enrol): keys
                          # already on the host are not looked for.
                          "evidence-keys-adopted",
                          # Owner decision 2026-11-05 (G41): the store
                          # verification compares no digest.
                          "reassert-skips-digest-check",
                          # A11 audit F1: lag counted from the newest copy.
                          "lag-from-newest-copy",
                          # A11 audit F2: the shipping units rate-limited as
                          # before, and the check blind to a stall.
                          "evidence-path-rate-limited",
                          "check-ignores-ship-delay",
                          # A11 audit F3: egress counts kept across a reload.
                          "egress-state-survives-reload",
                          # The handle repeats at the next boot.
                          "egress-instance-ignores-boot",
                          # A11 audit F4: statuses beside their own alert.
                          "check-status-ignores-silence",
                          # A11 audit F6: the hosts file's enrolled key and
                          # generation 0 ignored.
                          "check-forgets-enrolled-key",
                          # A11 audit F5: uninstall keeps the fetch unit's
                          # state directory.
                          "uninstall-keeps-fetch-state",
                          # A11 audit session 2, G2: the expected digest
                          # read from the path being verified.
                          "store-verify-trusts-receipt",
                          # G4: the egress table listed in the re-assert
                          # unit's own (empty) network namespace.
                          "reassert-nft-in-own-netns",
                          # Session 2, low: one trigger for a missing and a
                          # quarantined store object.
                          "reassert-store-trigger-missing",
                          # Owner decisions 2026-11-05 (G1 / G42): store
                          # custody and recovery.
                          "custody-skips-file-sources",
                          "custody-skips-closures",
                          "custody-admits-undigested",
                          "custody-cache-ignores-signature",
                          "recovery-discards-evidence",
                          "recovery-trusts-store-bytes",
                          # The A11 drill's findings D1-D9.
                          "evidence-path-changed-only",
                          "sink-cli-equals-only", "check-ignores-acks",
                          "check-ignores-containment", "contain-unsigned",
                          "refusal-names-no-copy", "handover-unverified",
                          "check-ignores-probe-announcement",
                          "sink-payload-unescaped",
                          # The A11 code review's findings 1-16.
                          "apt-closure-member-stays-missing",
                          "fetch-skips-missing-member",
                          "fetch-unit-paths-diverge",
                          "containment-unbound", "handover-to-enrolled-id",
                          "retired-without-successor-ok",
                          "tree-tear-by-shape", "contained-agent-applies",
                          "lag-ignores-check-state", "path-unit-not-migrated",
                          "ack-by-sequence-only",
                          "custody-forgets-before-rebuild",
                          "evidence-copy-unbounded", "ship-no-backoff",
                          "outbox-temporary-inside", "custody-prefixes-only",
                          "egress-ignores-counter", "evidence-aged-by-mtime",
                          "uninstall-discards-evidence-silently",
                          "self-test-any-verb", "hosts-retired-fifth-only",
                          "custody-ignores-leftovers",
                          "custody-skips-unrecorded",
                          "custody-rebuild-unsynced",
                          "ship-runs-concurrently",
                          "containment-duplicate-is-replay",
                          # The A11 code review, round 2.
                          "probe-shares-connection", "lag-state-fails-open",
                          "ack-detections-only", "successor-chain-one-step",
                          "ship-backoff-reaches-timeout",
                          "egress-cap-advances-all", "uninstall-ignores-asides",
                          "tree-marker-on-reuse", "containment-sequence-unsynced",
                          "egress-unit-ignores-table",
                          # reprobuild-pm issue 2026-11-16: the observer
                          # is not tied to the host's nftables.service.
                          "egress-unit-ignores-host-ruleset",
                          # reprobuild-pm issue 2026-11-18: a reset of the
                          # egress table's counters in place.
                          "egress-ignores-counter-reset",
                          # reprobuild-pm issue 2026-11-21: a set reset,
                          # and two unread instances compared.
                          "egress-shortfall-while-set-not-full",
                          "egress-reset-bound-ignores-set-reset",
                          "egress-unread-instance-compared",
                          # The A11 code review, round 3.
                          "sink-close-in-finally", "egress-owed-by-listing",
                          "egress-owed-dropped-at-reload",
                          "check-state-empty-is-valid",
                          "probe-undelivered-is-refused",
                          "ack-rules-cli-only",
                          "uninstall-discards-unrecorded",
                          "egress-state-empty-is-valid",
                          "alert-seq-zero-is-none",
                          # The A11 code review, round 4.
                          "allow-source-field", "uninstall-skips-ack-refusal",
                          "override-unrecorded", "seq-zero-sentinel",
                          "containment-skew-ignored",
                          "signer-close-in-finally",
                          "signer-constant-tuple-return",
                          "stale-helper-accepted",
                          "override-signs-other-bytes",
                          "override-empty-signature",
                          "override-keyless-unsigned",
                          "override-write-error-swallowed",
                          "sim-stop-in-finally", "fresh-skips-included",
                          "fresh-skips-outside-tree",
                          "fresh-skips-c-sources", "fresh-skips-headers",
                          "fresh-skips-static-reads",
                          "fresh-ignores-list-binary",
                          "override-sig-write-error-swallowed",
                          "verify-accepts-missing-key", "sim-skips-stop",
                          # Round 8: §13 decision 81.
                          "override-rollback-removes-sig",
                          "discard-verify-ignores-completion",
                          "discard-verify-completion-sig-alone",
                          "discard-verify-skips-intent-digest",
                          "discard-verify-skips-completion-signature",
                          "discard-verify-reports-intent-objects",
                          "discard-completion-held-by-cleanup-error",
                          "discard-completion-skips-sync",
                          "finish-trusts-kept-list",
                          "evidence-reported-removed-unchecked",
                          "ship-ok-without-sink-configuration",
                          "sink-config-removed-in-step-4",
                          "ledger-copy-removed-with-the-rest",
                          "empty-state-root-reported-vaguely",
                          "empty-state-root-left-unfinished",
                          "state-removal-rerun-unwired",
                          "state-removal-token-not-required",
                          "pre-bootstrap-root-rmdir",
                          "inputs-removed-and-restored",
                          "input-mode-owner-not-restored",
                          "input-metadata-after-ledger-copy",
                          "etc-input-rewritten-in-step-4",
                          "etc-sweep-rewrites-inputs",
                          "run-repro-rewrites-inputs",
                          "store-remover-rewrites-inputs",
                          "new-floors-removed",
                          "prior-mode-captured-after-takeover",
                          "unmarked-prior-trusted",
                          "token-dir-unchecked",
                          "token-not-bound-to-install",
                          "corrupt-input-record-continues",
                          "record-dir-link-followed",
                          "token-binds-inode-only",
                          "bootstrap-leaves-log-dir",
                          "verify-skips-log-dir",
                          "record-read-by-path",
                          "records-dir-identity-unchecked",
                          "records-dir-left-open",
                          "token-cleared-before-anchors",
                          "bootstrap-identity-reopened",
                          "bootstrap-identity-not-recorded",
                          "bootstrap-wiring-reopens",
                          "identity-removed-before-ledger-copy",
                          "state-gone-from-addon-dir-alone",
                          "token-cleared-before-identity",
                          "first-use-without-ledger-copy",
                          "evidence-ship-runs-as-root",
                          "evidence-ship-unix-sockets",
                          "ship-decoded-as-root",
                          "outbox-written-by-path",
                          "egress-units-unix-sockets",
                          "contain-records-before-quiesce",
                          "contain-busy-unknown-is-idle",
                          "contain-resume-reports-already",
                          "uninstall-forgets-ship-state",
                          "apply-skips-egress-reload",
                          "reassert-skips-egress-reload",
                          "read-only-commands-reload-egress",
                          "egress-reset-not-in-heartbeat",
                          "egress-check-unlocked",
                          "egress-check-dac-override",
                          "egress-drop-follows-links",
                          "egress-drop-leaves-dirs",
                          "ship-backoff-ignores-drop",
                          "harvest-failure-fails-step",
                          "uninstall-ignores-drop",
                          "migration-skips-egress-check",
                          "migration-skips-ship-identity",
                          "legacy-move-unlinks-first",
                          "legacy-move-skips-outbox",
                          "legacy-ship-ungated",
                          "legacy-left-not-rerun",
                          "legacy-outbox-not-dir-raises",
                          "legacy-state-newer-dropped",
                          "legacy-move-ignores-ship-lock",
                          "path-unit-ignores-legacy-outbox",
                          "aside-failure-not-left",
                          "aside-dir-planted-file-kept",
                          "legacy-outbox-removed-when-empty",
                          "legacy-move-ignores-confined-lock",
                          "confined-lock-root-owned",
                          "ship-lock-repair-skipped",
                          "legacy-left-read-by-path",
                          "enrol-outbox-chmod-by-path",
                          "contain-ships-before-stop",
                          "contain-queued-means-unseen",
                          "contain-drops-queued-original",
                          "contain-queue-unlocked",
                          "reissue-newest-by-arrival",
                          "reissue-stale-release-ignored",
                          "containment-format-lenient",
                          "reissue-cites-unchecked",
                          "reissue-liveness-at-reissue",
                          "reissue-staleness-skipped",
                          "reissue-after-release-accepted",
                          "reissue-counts-when-refused",
                          "contain-reissue-uncited",
                          "delegated-count-dir-needs-read",
                          "egress-units-unhardened",
                          "egress-check-sees-credential",
                          "egress-check-filter-without-network-io",
                          "outbox-listed-by-path",
                          "confined-output-unescaped",
                          "confined-copy-shared",
                          "verify-absent-dir-without-identity-noted",
                          "unbound-when-no-birth-time",
                          "identity-file-torn-accepted",
                          "uninstall-records-dir-unbound",
                          "verify-first-use-silent",
                          "record-read-blocking",
                          "record-read-unbounded",
                          "operator-read-blocking",
                          "corrupt-check-after-gate",
                          "resume-without-marker",
                          "marker-not-bound-to-intent",
                          "marker-before-sync",
                          "marker-signature-unchecked",
                          "state-removed-after-root-failure",
                          "intent-overwrites-existing",
                          "discard-completed-objects-present",
                          "discard-failed-removal-counted-as-kept",
                          "discard-completion-key-read-late",
                          "discard-completion-failure-discards-key",
                          "discard-completion-sync-error-swallowed",
                          "fresh-ignores-listings",
                          # Uninstall's step 0 (spec §6.4; §13 decision
                          # 122): no uninstall over a pending marker.
                          "uninstall-skips-pending-check",
                          "fresh-accepts-user-config",
                          "fresh-accepts-nimble-path",
                          "fresh-trusts-mtime",
                          # An agent apply may weaken a unit's confinement
                          # (a new whole-floor waiver, a new exception, a
                          # waived unit moved onto root) unattended: the
                          # asymmetry spec §10.1 *An agent apply never
                          # weakens the floor* closed
                          # (t_addon_agent_cannot_weaken_the_floor).
                          "agent-may-weaken-floor",
                          # A legacy agent's take-over is judged by the
                          # stored user profile's byte length, so the
                          # bootstrapped host's stored empty profile counts
                          # as an operator's generation and the take-over is
                          # refused (t_addon_agent_cannot_weaken_the_floor).
                          "agent-take-over-reads-stored-bytes",
                          # An agent apply may add, change or remove a
                          # drop-in over a unit the profile does not define
                          # (a package's, which may run as root) unattended
                          # (t_addon_agent_cannot_weaken_the_floor).
                          "agent-may-change-package-dropins",
                          # A switch while the host is still booting is not
                          # refused, so a base unit still starting is
                          # recorded as not running and a hand-back stops it
                          # (§13 decision 201; t_addon_base_state_while_booting).
                          "booting-switch-not-refused",
                          # Under --accept-booting a unit with a queued start
                          # job, or one that is activating, is still recorded
                          # as systemd reported it (inactive), so a hand-back
                          # stops it (§13 decision 201;
                          # t_addon_base_state_while_booting).
                          "booting-queued-recorded-inactive",
                          # The switch takes --accept-booting but records a
                          # unit the boot is starting as systemd reported it:
                          # ``countStarting`` is dropped where the switch
                          # decides it, before ``preObserve`` (§13 decision
                          # 201; t_addon_base_state_while_booting).
                          "booting-switch-count-starting-dropped",
                          # A recovery during the boot (a replay, a revert, a
                          # record-only replay) is not exempt: refused without
                          # --accept-booting, and a unit the boot is starting
                          # recorded as not running (§13 decision 201;
                          # t_addon_base_state_while_booting).
                          "booting-switch-recovery-exempt-dropped",
                          # A unit the profile names by an alias is matched
                          # against list-jobs by that alias only, so its
                          # queued start job (listed under its primary name)
                          # is missed and it is recorded as not running
                          # under --accept-booting (§13 decision 201;
                          # t_addon_base_state_while_booting).
                          "booting-queued-alias-unmatched",
                          # `repro system rollback --accept-booting` on a host
                          # that is not an add-on host is not refused (§13
                          # decision 201; t_system_rollback_accept_booting).
                          "system-rollback-accept-booting-not-refused",
                          # An operator digest alone exempts an agent apply
                          # from the agent refusal, pinned to no reviewed
                          # plan (spec §10.1;
                          # t_addon_operator_reviews_and_applies_an_agent_manifest).
                          "operator-apply-unpinned",
                          # `repro deploy-agent --operator-plan` registers
                          # the agent's state as an apply does
                          # (t_addon_operator_reviews_and_applies_an_agent_manifest).
                          "operator-plan-writes",
                          # `--operator-apply` applies whatever plan the
                          # manifest gives now, never comparing the digest
                          # the operator reviewed (same test).
                          "operator-apply-skips-digest-check",
                          # The Arch track: the store's placement by root
                          # filesystem.
                          "repro-root-plain-dir-on-btrfs",
                          "uninstall-keeps-repro-subvolume",
                          # The apply's own `.deb`-closure refusal on Arch
                          # removed, so only the realisation refuses.
                          "arch-apply-skips-deb-closure-check",
                          # The engine's add-on-arch realisation accepts a
                          # `.deb` closure (repro_profile_compile/
                          # addon_realisation); the static binary only
                          # carries the name.
                          "arch-realisation-accepts-deb-closure",
                          # The pacman backup-file takeover: the observer
                          # blind to %BACKUP%, and a restore that ignores
                          # the MD5 rule (takeover.nim).
                          "observer-ignores-backup",
                          "takeover-restores-recorded-bytes",
                          "takeover-skips-write-recheck",
                          "takeover-replay-refuses",
                          # Omarchy as a third owner: the base-layer path
                          # set read as empty (omarchy.nim).
                          "omarchy-path-set-empty",
                          # The switch's root snapshot (root_snapshot.nim,
                          # AR4).
                          "snapshot-cleanup-number",
                          "snapshot-sweep-ignores-retention",
                          "uninstall-keeps-snapshots",
                          "snapshot-sweep-ignores-revert-marker",
                          "recovery-skips-snapshot-sweep",
                          # The network class and its guard (AR5;
                          # network_link.nim, network_guard.nim, the switch
                          # and recovery).
                          "network-skips-arping-probe",
                          "network-manager-by-config-files",
                          "network-undeclarable-accepted",
                          "network-link-name-in-use-accepted",
                          "network-host-address-accepted",
                          "guard-skips-arm",
                          "guard-disarms-on-success",
                          "recovery-replays-armed",
                          "guard-ignores-default-route",
                          "guard-trusts-syslog-identifier",
                          "guard-confirm-any-session",
                          "guard-accepts-own-address",
                          # Living under pacman and Omarchy updates (AR6;
                          # generation0.nim, alpm_hook.nim, omarchy_hook.nim).
                          "alpm-hook-without-timeout",
                          "alpm-hook-without-exit0",
                          "alpm-hook-ignores-pacnew",
                          # The ALPM hook's log as an evidence input (spec
                          # §7.8; AR7): the deploy agent's cursor and the
                          # evidence harvest read only the apt hook's
                          # (t_addon_evidence_ships_off_host).
                          "harvest-apt-hook-only",
                          "omarchy-hook-without-timeout",
                          "omarchy-hook-no-unprivileged-record",
                          "omarchy-hook-writer-follows-links",
                          "omarchy-hook-remover-follows-links",
                          "omarchy-hook-preflight-skips-walk",
                          "omarchy-objects-link-form",
                          "guard-events-unlogged",
                          "debian-objects-link-form",
                          "arch-objects-copy-form",
                          # §13 decisions 50 and 206: an EnvironmentFile=
                          # the generation installs as a copy is refused,
                          # or accepted whatever its bytes
                          # (t_addon_floor_round7).
                          # §7.2/§7.3: a recovery's unchanged exclusive
                          # unit, failed with its group populated, is not
                          # confirmed exited before it starts again
                          # (t_addon_switch_planning,
                          # e2e_addon_refused_recovery_keeps_its_record).
                          "recovery-skips-stubborn-instance",
                          "installed-copies-refused",
                          "installed-copies-unverified",
                          "pacnew-not-held",
                          "omarchy-link-not-converted",
                          "conversion-skips-recheck",
                          "conversion-refusal-unrecorded",
                          "conversion-refusal-commits",
                          "omarchy-override-not-rechecked",
                          "refused-switch-leaves-units-stopped",
                          "snapshot-timeout-drops-record",
                          "retention-verb-skips-host-lock",
                          "apply-sweeps-per-layer",
                          "self-revert-keeps-snapshot",
                          "conversion-done-ignores-attributes",
                          # `fingerprint diff` compares two fingerprints
                          # whose exclusion-set digests differ or are
                          # missing, without refusing (§13 decision 205;
                          # t_addon_fingerprint_exclusion_digest).
                          "fingerprint-diff-ignores-exclusions",
                          # --normalise-exclusions applies only the before
                          # side's own set, to the before side alone, not
                          # the union to both (decision 205).
                          "normalise-exclusions-one-side",
                          # The exclusion-set digest leaves the volatile
                          # sysctl keys out, so adding one does not change
                          # it (decision 205).
                          "exclusion-digest-omits-sysctl-keys",
                          # A committed generation without a
                          # linux.addOnTool keeps the launcher link, as
                          # d6f04a2843 did (decision 204;
                          # t_addon_tool_launcher_unlink_on_empty).
                          "launcher-link-kept-without-tools",
                          # The migration's adoptions keep the legacy
                          # agent's bytes and unit states as their first
                          # touch, so a hand-back restores them (decision
                          # 203; t_addon_migration_prebootstrap_handback).
                          "handback-keeps-legacy-first-touch",
                          # agent-enrol inherits a floor below a sequence
                          # an add-on generation committed, or below the
                          # add-on agent's own (decision 210;
                          # t_addon_agent_enrol).
                          "agent-enrol-accepts-downgrade",
                          # The launcher link, alone in the addOnTool
                          # directory, keeps the directory and its ledger
                          # record after the last tool left (decision 204;
                          # t_addon_tool_launcher_unlink_on_empty).
                          "launcher-link-blocks-tool-dir",
                          # A migration's adopted kernel parameter keeps the
                          # legacy agent's value as its first touch, so a
                          # hand-back writes that value back (decision 203;
                          # t_addon_migration_prebootstrap_handback).
                          "handback-keeps-legacy-sysctl",
                          # A local rollback pauses its agents only after
                          # it committed (spec §9.3; A18,
                          # t_addon_rollback_pauses_before_commit and
                          # e2e_addon_rollback_pauses_before_commit).
                          "rollback-pauses-after-commit",
                          # The full engine's agent tick decides whether it
                          # is paused outside the host apply lock, so a
                          # rollback can commit between its check and its
                          # apply (spec §9.3, A18; caught by
                          # t_addon_rollback_pauses_before_commit).
                          "engine-tick-pause-check-unlocked",
                          # `repro system adopt` takes the drift flags and
                          # an adopt that carries one converges the account
                          # (spec §11.2, A18;
                          # t_addon_adopt_refuses_the_drift_flags,
                          # e2e_addon_adopt_refuses_the_drift_flags).
                          "adopt-accepts-drift-flags",
                          # An adopt of one address converges an account
                          # an earlier adopt claimed instead of holding it
                          # (spec §11.2 step 3;
                          # t_addon_adopt_refuses_the_drift_flags,
                          # e2e_addon_adopt_refuses_the_drift_flags).
                          "adopt-converges-held-accounts",
                          # The replay of an interrupted adopt converges a
                          # file an earlier adopt claimed (spec §11.2 step 3;
                          # t_addon_adopt_replay_holds_a_file_an_earlier_adopt_claimed).
                          "adopt-replay-converges-held-file",
                          # A fleet cache copy of a `.deb` is used unchecked
                          # (spec §8.3 item 1, A18;
                          # t_addon_live_mirror_closure_realises_after_the_archive_drops_a_deb).
                          "deb-copy-skips-lock-check",
                          # The copy's SHA-256 is not compared, only its
                          # size, and its scratch directory is a name any
                          # local user can predict and plant (A18;
                          # t_addon_live_mirror_closure_realises_after_the_archive_drops_a_deb).
                          "deb-copy-skips-hash-check",
                          "deb-copy-predictable-scratch",
                          # The binary cache's soft-cap sweep keeps no
                          # payload of a pinned entry key, or never runs
                          # (spec §8.3 item 1, A18;
                          # t_addon_live_mirror_deb_copies_survive_soft_cap_eviction).
                          "bcache-pins-unresolved",
                          "bcache-skips-soft-cap",
                          "bcache-pins-skip-deps",
                          # A pin-list merge locks on a name the cache's pin
                          # directory reads (A18; same test).
                          "deb-copy-pin-lock-visible",
                          # The firewall class (spec §4.1, §7.2 step 6, §13
                          # decision 6; A18 deliverable 4;
                          # t_addon_firewall_class, e2e_addon_firewall_class).
                          "firewall-own-table",
                          "firewall-skips-validation",
                          "firewall-guesses-manager",
                          "firewall-agent-admits",
                          # The firewall manager reloads before the removed
                          # carriers' preserved bytes are back (A18 review;
                          # t_addon_firewall_class).
                          "firewall-reloads-before-restore"]

when AddonMutation.len > 0 and AddonMutation notin KnownAddonMutations and
    AddonMutation notin KnownAgentMutations:
  {.error: "unknown -d:reproAddonMutation=" & AddonMutation.}

template mutated*(name: static string): bool =
  ## True only in the build compiled with ``-d:reproAddonMutation=<name>``.
  static:
    doAssert name in KnownAddonMutations, "unknown add-on mutation " & name
  AddonMutation == name

const TestPauseSeam* = AddonMutation in ["pause-before-write",
                                         "pause-before-write-no-recheck",
                                         "kept-units-still-stopped",
                                         "apply-prints-reviewed-plan"]
  ## The write-time re-check gate's pause seam is compiled in (a test-only
  ## build; see the table above). False in every product build.
