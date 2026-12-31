set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

REPOMIX_OUT_DIR := env('REPOMIX_OUT_DIR', 'repomix')

default:
    just lint

# Each `nim c` runs at most N C compilers (`--parallelBuild:N`). N is
# REPRO_BUILD_JOBS when set, else a RunQuota grant, else NIX_BUILD_CORES in a
# real Nix build only (the dev shell overwrites that variable with its own),
# else min(cores / 2, GiB available, 8). The first line of the log says which:
# scripts/lib/build_width.sh. `REPRO_BUILD_JOBS=4 just build` lowers it.
build:
    mkdir -p test-logs
    bash ./scripts/build_apps.sh 2>&1 | tee test-logs/build.log

# scripts/build_apps.sh's own control flow -- artifact accounting, the
# verdict line, and the C-compile width each `nim c` receives -- driven in
# throwaway sandboxes against a fake `nim`. About half a minute; no toolchain.
test-build-apps-script:
    bash ./tests/unit/t_build_apps_reports_failure.sh

# Bootstrap-And-Self-Build B5: materialise the host's ./build/bin/repro
# artefact from nim when it is not already on disk, of this platform's
# machine format, and newer than the sources the bootstrap build reads.
# Idempotent; otherwise drives scripts/build_apps.sh to compile every
# entrypoint in apps/entrypoints.txt (including ``repro``) via the
# same path the engine-built ``apps`` collection uses. The ``test``
# recipe + ``scripts/run_tests.sh`` call this first so a fresh checkout
# without a pre-built engine binary still boots.
#
# The decision lives in scripts/bootstrap_guard.sh, not here. It used to
# be inline and it named ``./build/bin/repro`` on every platform — the
# LINUX artefact — so on Windows, where ``build/`` is shared with a WSL
# checkout of the same tree, it tested the wrong file for existence AND
# compared source freshness against the wrong file's mtime. Moving it out
# is what makes it testable: tests/integration/
# t_bootstrap_guard_names_the_host_artefact.nim drives the script against
# staged fixture trees, so a guard that silently does nothing is a red
# case rather than a quiet full rebuild (or a quiet skipped one).
#
# THE CLI IS TWO IMAGES, AND THE GUARD NAMES BOTH. This is the note the
# per-recipe comments below refer back to. `build/bin/repro` is the THIN
# DAEMON CLIENT (`apps/repro-client/repro_client.nim`): it hands a routable
# quiet non-terminal `repro build` to the per-user daemon and `execv`s
# `build/bin/reprobuild` — the ENGINE, `apps/repro/repro.nim` — for
# everything else. So a tree carrying only `build/bin/repro` passes every
# format/freshness clause (the thin client is the LAST entrypoint
# `build_apps.sh` links, hence always the freshest thing in `build/bin`) and
# then answers every invocation with "no reprobuild image to fall back to".
# `scripts/bootstrap_guard.sh` therefore also requires the engine to exist.
#
# The consequence for any recipe that compiles the CLI itself rather than
# calling this one: it must build BOTH, or it leaves the other image at
# whatever the last recipe or `build_apps.sh` run happened to leave behind.
# See `libs/repro_core/src/repro_core/cli_images.nim` for the two names.
#
# AND THE ENGINE'S GRAPH HELPER IMAGE, `build/bin/reprobuild-helper`
# (`apps/reprobuild-helper`). The engine runs the build graph's own helper
# commands (provider compile, interface extraction, profile compile and
# probe, dev-env introspection and rendering, CMake regeneration) with it and
# refuses to run them itself when it is missing, so the guard requires it too,
# and a recipe that compiles the engine compiles the helper beside it.
bootstrap:
    @decision="$(bash ./scripts/bootstrap_guard.sh decide .)"; \
    case "${decision}" in \
        bootstrap*) \
            echo "bootstrapping $(bash ./scripts/bootstrap_guard.sh host-exe ./build/bin/repro) from nim (${decision#bootstrap })..."; \
            mkdir -p test-logs; \
            bash ./scripts/build_apps.sh 2>&1 | tee test-logs/bootstrap.log; \
            ;; \
        *) \
            echo "$(bash ./scripts/bootstrap_guard.sh host-exe ./build/bin/repro) already built; skipping bootstrap (${decision#skip })"; \
            ;; \
    esac

# Run in this producer's development environment. Freshness and both healthy
# library paths belong to the explicitly selected graph edge. The recipe
# compiles against this checkout's DSL, so bootstrap the source-matched CLI
# rather than handing a newer action payload to an older ambient engine.
# The existing bootstrap may build its app artifacts; the selected graph
# still contains only the native library producer.
hcr-agent-lib: bootstrap
    ./build/bin/repro build --tool-provisioning=path --daemon=off .#hcr-agent-lib

# ReproOS add-on mode. `addon-static` builds the musl-static add-on `repro`
# for the named architectures (amd64 arm64 armhf) and writes its published
# SHA256SUMS under build/addon/. The `e2e_addon_*` recipes are the add-on's
# acceptance gates: each runs in disposable guests it creates and destroys
# (KVM for amd64, TCG for arm64/armhf). Bases: REPRO_ADDON_BASES; falsifying
# runs: REPRO_ADDON_MUTATION=<name> (the gate must then fail); the Incus
# inner loop: REPRO_ADDON_BACKEND=incus. See scripts/run_addon_gate.sh.
addon-static *ARCHES="amd64 arm64 armhf":
    bash ./scripts/build_addon_static.sh {{ARCHES}}

e2e_addon_bootstrap_uninstall_byte_identity:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_bootstrap_uninstall_byte_identity

# Bundles: a selection bundle made by this tree's packaged repro, published
# to a local bare repository and restored in a plain rootless podman
# container (debian:bookworm-slim, no Nix store, no network), builds the
# selection with no producer action. Fails when podman cannot run. See
# scripts/run_bundle_container_gate.sh.
e2e_bundle_restores_on_a_plain_machine:
    bash ./scripts/run_bundle_container_gate.sh

# A16 (spec §6.5): image synthesis and remote bootstrap. Both run the full
# engine of this checkout on the build host: `just build` first.
e2e_addon_zero_touch_image_synthesis_boots_converged:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_zero_touch_image_synthesis_boots_converged

e2e_addon_anywhere_remote_bootstrap_converges_clean_guest:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_anywhere_remote_bootstrap_converges_clean_guest

e2e_addon_preflight_is_zero_write:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_preflight_is_zero_write

# The Arch add-on gates, on the Arch test bed's btrfs and ext4 guests.
# The pending-switch gate stops a switch at a seam, so it runs the seam build.
e2e_arch_addon_apt_closure_refused:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_apt_closure_refused

e2e_arch_addon_bootstrap_uninstall_byte_identity:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_bootstrap_uninstall_byte_identity

e2e_arch_addon_uninstall_refuses_pending_switch:
    REPRO_ADDON_TEST_SEAMS=1 REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_uninstall_refuses_pending_switch

e2e_arch_addon_preflight_is_zero_write:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_preflight_is_zero_write

e2e_arch_addon_store_placement_by_root_fs:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_store_placement_by_root_fs

# The pacman collision gates: one fixture per row of the decision table, a
# taken-over backup file across package upgrades and removal, and the Debian
# removal gate's sequence unchanged on the Arch guests.
e2e_arch_addon_collision_matrix:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_collision_matrix

e2e_arch_addon_takeover_survives_package_upgrade:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_takeover_survives_package_upgrade

# AR6: pacman -Syu through the pinned 14-date Arch Linux Archive window under
# a running add-on (arch_window.nim), and a systemd major outside a test
# matrix (the seam build) refusing the next apply.
e2e_arch_addon_archive_window_replay:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_archive_window_replay

e2e_arch_addon_unsupported_major_refuses:
    REPRO_ADDON_TEST_SEAMS=1 REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_unsupported_major_refuses

# AR6: the ALPM hook's reports (.pacnew, .pacsave, a package over a ledger
# path, a packaged hook of its name) and its bound (failing, hanging and
# missing verification).
e2e_arch_addon_alpm_hook_reports:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_alpm_hook_reports

# AR6: AR1's byte-identity sequence on the Omarchy VM with the post-update
# hook in generation 0, and the no-follow controls at bootstrap and uninstall.
e2e_omarchy_addon_hook_uninstall:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_hook_uninstall

# AR6: an Omarchy host whose generation still holds the add-on's links into the
# static tree (its ID became omarchy) has them turned into copies (decision 189).
e2e_omarchy_addon_link_form_converted:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_link_form_converted

# AR6: omarchy update to the test bed's second Omarchy version with a fixture
# migration; the post-update hook's report, and an expired sudo credential.
e2e_omarchy_addon_post_update_hook_reports:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_post_update_hook_reports

e2e_arch_addon_removal_respects_ledger:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_removal_respects_ledger

# A take-over's restore decided again before it is carried out, and a replay
# that keeps what it cannot restore: the seam build pauses the switch.
e2e_arch_addon_takeover_restore_rechecked:
    REPRO_ADDON_TEST_SEAMS=1 REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_takeover_restore_rechecked

# Omarchy as a third owner: preflight records the Omarchy path set, and a
# plan refuses a prefix, a file or a unit Omarchy's scripts write unless it
# is acknowledged; on plain Arch the same profile meets only the package
# rules.
e2e_omarchy_addon_base_layer_refusal:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_base_layer_refusal

e2e_arch_addon_no_base_layer_on_plain_arch:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_no_base_layer_on_plain_arch

# Falsifying mutation of the switch's self-revert deletion of its root
# snapshot (spec ReproOS-Add-On-Mode §7.2, §13 decision 105), for the Omarchy
# cell of t_e2e_addon_confirm_or_revert (the gate must then fail on the
# snapshot left behind):
#   REPRO_ADDON_MUTATION=self-revert-keeps-snapshot REPRO_ADDON_BASES=omarchy-amd64 \
#     bash ./scripts/run_addon_gate.sh t_e2e_addon_confirm_or_revert

# AR4: A4's switch gates and A5's crash and rollback gates, with the same
# steps and checks, on the Arch guests (and A5's on the Omarchy VM). What
# differs per base -- the guest, its cron unit, a package's conffile, the
# Omarchy account, a reboot after the test bed's pacman installs and the
# Arch-family boot variance -- is tests/e2e/addon/gate_bases.nim's. Every
# gate runs, and the recipe fails when any did.
e2e_arch_addon_switch_gates:
    #!/usr/bin/env bash
    rc=0
    for t in t_e2e_addon_switch_is_planned_exactly t_e2e_addon_exclusive_never_overlaps t_e2e_addon_gc_keeps_current_and_previous; do
      REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh "$t" || rc=1
    done
    exit $rc

e2e_arch_addon_crash_and_rollback_gates:
    #!/usr/bin/env bash
    rc=0
    for t in t_e2e_addon_hard_reset_at_every_step t_e2e_addon_base_boots_without_store t_e2e_addon_confirm_or_revert; do
      REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh "$t" || rc=1
    done
    exit $rc

# AR4: the switch's own root snapshot (spec §7.2, §8.5).
e2e_omarchy_addon_root_snapshot_rollback:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_root_snapshot_rollback

e2e_arch_addon_root_snapshot_setting:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-ext4-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_addon_root_snapshot_setting

# The network class and its guard (milestone AR5): the Omarchy VM and a
# plain Arch helper on a test LAN (tests/e2e/addon/network_gate_support.nim).
# The refusal gate also runs on a systemd-networkd Arch guest; the guard's
# state-machine gate needs the seam build (its MS-2 run hands the switch a
# connection the planner refuses, below the planner).
e2e_omarchy_addon_network_link_adds_only:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_network_link_adds_only

e2e_addon_network_class_refusals:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64,arch-ext4-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_network_class_refusals

e2e_omarchy_addon_network_refuses_lan_duplicate:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_network_refuses_lan_duplicate

e2e_omarchy_addon_network_guard_reverts_lost_address:
    REPRO_ADDON_TEST_SEAMS=1 REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_network_guard_reverts_lost_address

e2e_omarchy_addon_network_guard_disarm_conditions:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_omarchy_addon_network_guard_disarm_conditions

e2e_addon_bootstrap_changes_nothing_preexisting:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_bootstrap_changes_nothing_preexisting

e2e_addon_bootstrap_installs_anchors_and_private_recipient_key:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_bootstrap_installs_anchors_and_private_recipient_key

e2e_addon_store_roots_and_btrfs:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_store_roots_and_btrfs

# The Arch test bed (tests/e2e/addon/arch_testbed.nim): two independent
# builds of every Arch guest and of the Omarchy VM from their pins agree,
# `pacman -Syu` on a fresh guest is a no-op, and a guest whose pacman names
# anything but its pin (an Arch Linux Archive date, or the Omarchy capture
# cache) is refused before any gate runs.
e2e_arch_testbed_is_pinned:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-arch-btrfs-amd64,arch-ext4-amd64,arch-old-systemd-amd64,omarchy-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_arch_testbed_is_pinned

# Capture the pinned Omarchy release (its ISO, repository databases and
# packages) into the Arch test bed's content cache and rewrite its SHA-256
# list, tests/e2e/addon/fixtures/omarchy/. Run only to change the pin set;
# commit the list it writes. `--restore` keeps the committed packages and
# rebuilds only the repository databases from them (the servers are rolling).
addon-omarchy-capture *ARGS:
    mkdir -p build/test-bin build/nimcache
    nim c --hints:off --warnings:off --nimcache:build/nimcache/capture_omarchy --out:build/test-bin/capture_omarchy tests/e2e/addon/capture_omarchy.nim
    ./build/test-bin/capture_omarchy {{ARGS}}

# The ownership-ledger and collision gates (A3). They run on the two
# supported bases by default; the Debian 12 upgrade source has no row here.
e2e_addon_collision_matrix:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_collision_matrix

e2e_addon_divert_survives_package_upgrade:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_divert_survives_package_upgrade

e2e_addon_removal_respects_ledger:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_removal_respects_ledger

e2e_addon_symlink_on_target_path_is_refused:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_symlink_on_target_path_is_refused

# The write-time re-check, made deterministic by a test-only pause seam:
# the default run uses the `pause-before-write` build (the seam is the
# gate's instrument); REPRO_ADDON_MUTATION=pause-before-write-no-recheck is
# its falsifying run.
e2e_addon_write_time_recheck:
    REPRO_ADDON_MUTATION="${REPRO_ADDON_MUTATION:-pause-before-write}" REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_write_time_recheck

# A4: the add-on switch and service transitions (Debian 13 and Ubuntu 24.04
# by default). Falsifying mutations: REPRO_ADDON_MUTATION=exclusive-as-plain-restart
# (exclusive_never_overlaps), sysctl-in-apply-namespace
# (net_sysctl_applies_in_host_namespace), path-based-write-follows-links
# (writes_never_follow_symlinks); the gate is then expected to fail.
# The deploy agent on an add-on host applies through the switch: migration
# of an agent that applied outside it restarts nothing, agent generations
# record deployment and sequence, rollback reaches them and pauses the agent
# (spec §7.4, §7.5, §9, §9.3).
e2e_addon_agent_generations_and_rollback:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_agent_generations_and_rollback

e2e_addon_switch_is_planned_exactly:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_switch_is_planned_exactly

e2e_addon_exclusive_never_overlaps:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_exclusive_never_overlaps

e2e_addon_gc_keeps_current_and_previous:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_gc_keeps_current_and_previous

e2e_addon_hostile_deb_cannot_escape_its_prefix:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_hostile_deb_cannot_escape_its_prefix

e2e_addon_closure_prefixes_survive_gc:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_closure_prefixes_survive_gc

e2e_addon_adopt_hand_configured_service:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_adopt_hand_configured_service

e2e_addon_to_reproos_conversion_keeps_state:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_to_reproos_conversion_keeps_state

e2e_addon_writes_never_follow_symlinks:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_writes_never_follow_symlinks

# A declared mode, group or copy form makes an fs.systemFile a private copy
# on an add-on host, never a link into the world-readable static tree.
e2e_addon_declared_mode_file_is_a_private_copy:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_declared_mode_file_is_a_private_copy

# Milestone A5: crash consistency, boot re-assertion, confirm-or-revert. The
# reset gate runs the seam build (run_addon_gate.sh selects it).
e2e_addon_hard_reset_at_every_step:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_hard_reset_at_every_step

e2e_addon_base_boots_without_store:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_base_boots_without_store

e2e_addon_confirm_or_revert:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_confirm_or_revert

# Milestone A7: secrets. The disk-scan gate runs the seam build (its second
# pass kills the tick mid-materialisation; run_addon_gate.sh selects it).
e2e_addon_no_plaintext_secret_on_disk:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_no_plaintext_secret_on_disk

e2e_addon_service_reads_only_its_credentials:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_service_reads_only_its_credentials

e2e_addon_recipient_key_rotation:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_recipient_key_rotation

e2e_addon_secrets_follow_generations:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_secrets_follow_generations

e2e_addon_secrets_without_memory_controller:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_secrets_without_memory_controller

t_addon_recipient_key_mode_checked_at_load:
    bash ./scripts/run_addon_unit_mutation.sh t_addon_recipient_key_mode_checked_at_load recipient-key-mode-unchecked

t_addon_secret_files_created_private_and_never_through_symlinks:
    bash ./scripts/run_addon_unit_mutation.sh t_addon_secret_files_created_private_and_never_through_symlinks secrets-write-then-narrow

e2e_addon_recovery_never_holds_up_boot:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_recovery_never_holds_up_boot

e2e_addon_refused_recovery_keeps_its_record:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_refused_recovery_keeps_its_record

# §6.4 step 0 / §13 decision 122 (milestone A11): uninstall refuses with
# EAddOnSwitchPending while a switch's pending marker exists. The switch
# is paused after its marker by the seam build and its apply SIGKILLed,
# with no reboot (a boot's re-assert would recover the marker first).
e2e_addon_uninstall_refuses_pending_switch:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_uninstall_refuses_pending_switch

e2e_addon_net_sysctl_applies_in_host_namespace:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-amd64,ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_net_sysctl_applies_in_host_namespace

# Milestone A8: the deploy agent's fetch/apply split (spec §9.1). Each
# gate runs on debian-12, debian-13 and ubuntu-24.04 by default; set
# REPRO_ADDON_MUTATION=<name> for its falsifying build.
e2e_addon_agent_end_to_end:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_agent_end_to_end

e2e_addon_compromised_fetch_cannot_write_etc:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_compromised_fetch_cannot_write_etc

e2e_addon_apply_unit_has_no_network:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_apply_unit_has_no_network

e2e_addon_fetch_substitutes_only_from_bootstrap_anchors:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_fetch_substitutes_only_from_bootstrap_anchors

e2e_addon_agent_refuses_management_path_classes:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_agent_refuses_management_path_classes

e2e_addon_hostile_archive_cannot_escape_staging:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_hostile_archive_cannot_escape_staging

e2e_addon_induced_health_failure_cannot_revert_below_floor:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_induced_health_failure_cannot_revert_below_floor

e2e_addon_fetch_unit_reaches_only_its_origins:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_fetch_unit_reaches_only_its_origins

e2e_addon_compromised_compiler_is_refused:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_compromised_compiler_is_refused

e2e_addon_engine_agent_enforces_a8:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_engine_agent_enforces_a8

e2e_addon_operator_applies_a_refused_agent_manifest:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_operator_applies_a_refused_agent_manifest

e2e_addon_engine_agent_no_plaintext_secret_on_disk:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_engine_agent_no_plaintext_secret_on_disk

e2e_addon_engine_agent_decoders_are_unprivileged:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_engine_agent_decoders_are_unprivileged

e2e_addon_sequence_floor_survives_and_is_root_only:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_sequence_floor_survives_and_is_root_only

# A18 (spec §9.3): a local rollback pauses every deploy agent before it
# commits; killed between two marker writes and after its commit (seam
# build). Falsifier: REPRO_ADDON_MUTATION=rollback-pauses-after-commit.
e2e_addon_rollback_pauses_before_commit:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_rollback_pauses_before_commit

# A18 (spec §11.2): `repro system adopt` refuses --reconcile-drift and
# --accept-drift and writes nothing; a later adopt holds the accounts an
# earlier one claimed (step 3). Falsifiers:
# REPRO_ADDON_MUTATION=adopt-accepts-drift-flags (the refusal) and
# REPRO_ADDON_MUTATION=adopt-converges-held-accounts (the hold).
e2e_addon_adopt_refuses_the_drift_flags:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_adopt_refuses_the_drift_flags

# A18 deliverable 4: linux.firewallRule through the host's firewall manager.
e2e_addon_firewall_class:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_firewall_class

e2e_addon_tick_observes_a_fresh_cycle:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_tick_observes_a_fresh_cycle

e2e_addon_profile_compiles_unprivileged:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_profile_compiles_unprivileged

e2e_addon_agent_apply_sets_net_sysctl_in_host_namespace:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_agent_apply_sets_net_sysctl_in_host_namespace

e2e_addon_stale_manifest_is_reported:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_stale_manifest_is_reported

e2e_addon_staging_swap_after_verify_is_refused:
    bash ./scripts/run_addon_gate.sh t_e2e_addon_staging_swap_after_verify_is_refused

# Milestone A10: living under apt and distribution release upgrades. The
# upgrade gates run against the time-shifted snapshot mirror
# (tests/e2e/addon/snapshot_mirror.nim), from images published before the
# point release they cross.
# The static add-on artefact must not depend on the checkout's path.
check-addon-static-reproducible ARCH="amd64":
    bash ./scripts/check_addon_static_reproducible.sh {{ARCH}}

e2e_addon_survives_point_upgrades:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-20260706-amd64,debian-13-20260831-amd64,ubuntu-24.04-20251213-amd64,ubuntu-26.04-20260731-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_survives_point_upgrades

e2e_addon_hook_reports_new_file_on_ledger_path:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64,ubuntu-26.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_hook_reports_new_file_on_ledger_path

e2e_addon_unattended_upgrades_week:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-13-20260831-amd64,ubuntu-24.04-20251213-amd64,ubuntu-26.04-20260731-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_unattended_upgrades_week

e2e_addon_debian_12_to_13_release_upgrade:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_debian_12_to_13_release_upgrade

e2e_addon_ubuntu_24_04_to_26_04_release_upgrade:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-ubuntu-24.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_ubuntu_24_04_to_26_04_release_upgrade

e2e_addon_apt_hook_never_blocks_dpkg:
    REPRO_ADDON_BASES="${REPRO_ADDON_BASES:-debian-12-amd64,debian-13-amd64,ubuntu-24.04-amd64,ubuntu-26.04-amd64}" bash ./scripts/run_addon_gate.sh t_e2e_addon_apt_hook_never_blocks_dpkg

t_addon_apt_hook_and_base_identity:
    bash ./scripts/run_addon_unit_mutation.sh t_addon_apt_hook_and_base_identity apt-hook-without-timeout
    bash ./scripts/run_addon_unit_mutation.sh t_addon_apt_hook_and_base_identity apt-hook-without-exit0
    bash ./scripts/run_addon_unit_mutation.sh t_addon_apt_hook_and_base_identity base-coupling-unflagged
    bash ./scripts/run_addon_unit_mutation.sh t_addon_apt_hook_and_base_identity base-matrix-unchecked
    bash ./scripts/run_addon_unit_mutation.sh t_addon_apt_hook_and_base_identity package-owner-absorbed

test-hcr-native-library-prerequisite:
    nim c -r -d:reproProviderMode --parallelBuild:2 --nimcache:build/nimcache/hcr-native-library-prerequisite --out:build/test-bin/t_hcr_native_library_prerequisite tests/integration/t_hcr_native_library_prerequisite.nim

test:
    mkdir -p test-logs
    bash ./scripts/run_tests.sh 2>&1 | tee test-logs/test.log

t: test

# N55. `tests/integration/buildusers/t_m6_buildusers_system_state.sh` (48
# checks) and `t_m6_default_install_unchanged.sh` (20 checks) were
# standalone: nothing in this file, in scripts/run_tests.sh or in CI named
# them, so their figures came from a route nothing else took. This recipe
# is that route.
#
# They are deliberately NOT wired into `just test`. Not because wiring is
# hard — because running them by accident is harmful: the first CREATES AND
# DELETES SYSTEM ACCOUNTS AND GROUPS and its own header says "Run it only on
# a disposable host, as root." A suite that ran it whenever the invoker
# happened to be root would mutate a developer's machine as a side effect of
# running tests. On any host that cannot run them the driver REFUSES,
# non-zero, naming the missing property; it never reports a skip as a pass.
# `just test` prints a notice saying this recipe exists.

# M6 build-user gates (48+20 checks) — disposable Linux host, as ROOT; mutates system accounts
test-buildusers:
    mkdir -p test-logs
    bash ./scripts/run_buildusers_gates.sh 2>&1 | tee test-logs/test-buildusers.log

# A notice, not a gate: it exits 0 whatever it finds, because "wire every one
# of these in" is a per-gate decision (several need root, a display server or
# a bootable host) and a red line nobody can action is how a suite trains its
# readers to ignore it. `just test` prints its one-paragraph form.

# Which shell gates under tests/integration/ does any recipe actually run?
list-standalone-gates:
    bash ./scripts/list_standalone_shell_gates.sh

# The dev shell installs the committed .pre-commit-config.yaml as the
# pre-commit hook here, and writes nothing into any other repository; a
# commit runs `just lint` in the dev shell and is refused when it fails.
# Enters the dev shell repeatedly and lints twice, so it is not part of
# `just test`. The commit hook's shell holds a permanent GC root for its
# closure (a local probe shell; `just lint` runs only its wiring check).
# A push of a commit whose tree-derived suite artifacts, or generated user
# docs, are stale is refused by the installed pre-push hook, which judges the
# pushed commit.
dev-shell-hooks:
    bash ./tests/test_dev_shell_entry_roots_its_closure.sh
    bash ./tests/test_dev_shell_writes_nothing_elsewhere.sh
    bash ./tests/test_dev_shell_hook_check_writes_nothing.sh
    bash ./tests/test_dev_shell_entry_from_scripts_writes_no_hook.sh
    bash ./tests/test_pre_commit_runs_lint_in_dev_shell.sh
    bash ./tests/test_pre_push_refuses_stale_suite_artifacts.sh
    bash ./tests/test_pre_push_refuses_stale_generated_user_docs.sh

# The test runner uses the host's RunQuota daemon, and keeps a private
# per-user endpoint only where no host service answers. Needs `runquota` and
# `runquotad`; see tests/test_run_tests_runquota_endpoint.sh.
test-run-tests-runquota-endpoint:
    bash ./tests/test_run_tests_runquota_endpoint.sh

# The tests that start a real `runquotad` stop it when they end early on an
# OS with no /proc (macOS), emulated on Linux by hiding /proc in a user and
# mount namespace. Needs `runquota`, `runquotad` and, on Linux, unprivileged
# user namespaces; see
# tests/test_runquota_daemon_tests_stop_their_daemon_without_proc.sh.
test-runquota-daemon-tests-stop-their-daemon-without-proc:
    bash ./tests/test_runquota_daemon_tests_stop_their_daemon_without_proc.sh

# The `nim check` sweep in `just lint` waits for one RunQuota lease and runs its
# checks as sub-leases of it, and runs at most four at a time where no daemon
# answers, instead of one per processor. Needs `runquota` and `runquotad`; see
# tests/test_lint_nim_checks_are_admitted.sh.
test-lint-nim-checks-are-admitted:
    bash ./tests/test_lint_nim_checks_are_admitted.sh

# The test phase of `just test` bounds every process's memory, so a runaway
# case dies of its own failed allocation rather than the host's OOM killer.
# Allocates up to 3 GiB in the control case; see
# tests/test_run_tests_bounds_process_memory.sh.
test-run-tests-bounds-process-memory:
    bash ./tests/test_run_tests_bounds_process_memory.sh

# VM gates started together in one tree share one checkout of the pinned
# gosti, made once under a lock; runs the real scripts/run_addon_gate.sh up
# to its backend check (no KVM, no guest). A few seconds; see
# tests/test_run_addon_gate_shares_one_gosti_worktree.sh.
test-run-addon-gate-gosti-worktree:
    bash ./tests/test_run_addon_gate_shares_one_gosti_worktree.sh

# The lint's `nim check` sweep runs no more checks at once than the memory
# available to it (a cgroup `memory.max`, or MemAvailable) holds, and names
# a check that is killed. Runs the real sweep in transient user scopes with
# `nim` replaced by a recorder; needs `systemd-run --user`. About a minute;
# see tests/test_check_nim_sources_fan_out_fits_memory.sh.
test-check-nim-sources-fan-out:
    bash ./tests/test_check_nim_sources_fan_out_fits_memory.sh

dev-env-full-regression:
    mkdir -p test-logs
    bash ./scripts/run_tests.sh 2>&1 | tee test-logs/dev-env-full-regression.log

integration-stackable-hooks:
    mkdir -p test-logs
    nim c -r \
        --nimcache:build/nimcache/integration-stackable-hooks \
        --out:build/test-bin/t_stackable_hooks_extracted_process_tree \
        tests/integration/t_stackable_hooks_extracted_process_tree.nim \
        2>&1 | tee test-logs/integration-stackable-hooks.log

# NDE0-A apt-jammy adapter unit tests.
# Exercises spec'd extractAptDeb / installAptDeb / installSystemdUnit
# against deterministic, locally assembled minimal .deb fixtures.
unit_nde0a_apt_jammy:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde0a_apt_jammy \
        --out:build/test-bin/t_nde0a_apt_jammy \
        libs/repro_dsl_stdlib/tests/t_nde0a_apt_jammy.nim \
        2>&1 | tee test-logs/unit_nde0a_apt_jammy.log

# NDE0-S native systemd-session package unit tests.
# Exercises spec'd materializeSystemdSession + minimal-viable
# fs.configFile / fs.managedBlock helpers (PAM stacks, /etc/passwd +
# /etc/group user blocks, serial-getty autologin drop-in, systemd-logind
# un-mask, user-session graphical-session targets). Configurable-driven
# cache-key invalidation per the spec NDE0-S acceptance criteria.
unit_nde0s_systemd_session:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde0s_systemd_session \
        --out:build/test-bin/t_nde0s_systemd_session \
        libs/repro_dsl_stdlib/tests/t_nde0s_systemd_session.nim \
        2>&1 | tee test-logs/unit_nde0s_systemd_session.log

# NDE0-D native dbus-broker package unit tests.
# Exercises spec'd materializeDbusBroker — dbus.socket + dbus.service
# unit files planted at /usr/lib/systemd/system/ (cascade-G fix; R9
# systemd 257.9 dropped /lib/systemd/system/ from UnitPath); messagebus
# system user managed blocks (NDE-spec-block triple-form sentinel);
# /var/lib/dbus spool placeholder; /etc/dbus-1/system.conf default
# policy; belt-and-braces /etc/systemd/system/dbus.socket symlink
# record. Configurable-driven cache-key invalidation
# (busActivationStrategy: broker | daemon) per NDE0-D acceptance.
unit_nde0d_dbus_broker:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde0d_dbus_broker \
        --out:build/test-bin/t_nde0d_dbus_broker \
        libs/repro_dsl_stdlib/tests/t_nde0d_dbus_broker.nim \
        2>&1 | tee test-logs/unit_nde0d_dbus_broker.log

# NDE0-G native graphics-stack package unit tests.
# Exercises spec'd materializeGraphicsStack — /etc/ld.so.conf.d/
# 00-reproos-linux.conf libpaths managedBlock contribution (NDE-spec-block
# triple-form sentinel, priority=100 foundation sort key) + the
# /usr/lib/systemd/system/repro-ldconfig.service Type=oneshot linker-
# cascade unit (cascade-G fix; R9 systemd 257.9 dropped /lib/systemd/
# system/ from UnitPath) + belt-and-braces /etc/systemd/system/ record
# + multi-user.target.wants activation symlink record. Configurable-
# driven cache-key invalidation (aptSnapshot, enableHardwareGl,
# fontPackages) per NDE0-G acceptance.
unit_nde0g_graphics_stack:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde0g_graphics_stack \
        --out:build/test-bin/t_nde0g_graphics_stack \
        libs/repro_dsl_stdlib/tests/t_nde0g_graphics_stack.nim \
        2>&1 | tee test-logs/unit_nde0g_graphics_stack.log

# NDE0-K native kernel package unit tests.
# Exercises spec'd materializeKernel — /build/config-used .config snapshot
# (6 spec'd CONFIG_X knobs: CONFIG_DRM, CONFIG_DRM_HYPERV, CONFIG_FB,
# CONFIG_USER_NS, CONFIG_OVERLAY_FS, CONFIG_VIRTIO_GPU; sorted-key
# emission for byte-stability; deterministic banner records
# kernelVersion + baseConfigVariant) + /build/bzImage v1 STUB (text
# marker recording source pin + configFile hash; deferred binary build)
# + /build/System.map v1 STUB + /build/KERNELRELEASE (resolved release
# string). Configurable-driven cache-key invalidation (all 6 enable*
# knobs + kernelVersion + baseConfigVariant) per NDE0-K acceptance.
# Closure-sharing acceptance #2 demonstrated at the package-output
# granularity: enableHypervDrm toggle re-keys configFile + bzImage +
# systemMap but leaves kernelRelease cached.
unit_nde0k_kernel:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde0k_kernel \
        --out:build/test-bin/t_nde0k_kernel \
        libs/repro_dsl_stdlib/tests/t_nde0k_kernel.nim \
        2>&1 | tee test-logs/unit_nde0k_kernel.log

# NDE-H1 native sway compositor package unit tests.
# Exercises spec'd materializeSway — /etc/sway/config with
# configurable bindsym lines (superKey + terminalApp + launcherApp +
# extraModelines propagate to rendered content + content-addressed
# store path) + /etc/ld.so.conf.d/00-reproos-linux.conf libpaths
# managedBlock contribution (NDE-spec-block triple-form sentinel
# scope=system, packageName=sway, blockId=libpaths, priority=500
# compositor sort key) + /usr/lib/systemd/system/sway-session.service
# Type=oneshot user-session unit (cascade-G fix; R9 systemd 257.9
# dropped /lib/systemd/system/ from UnitPath) + /etc/wayland-sessions/
# sway.desktop XDG session entry. Naming decision: packageName="sway"
# (Tier-1 native is true to identity; Hyprland-the-package is the
# future NDE-Hp1 milestone).
unit_nde_h1_sway:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde_h1_sway \
        --out:build/test-bin/t_nde_h1_sway \
        libs/repro_dsl_stdlib/tests/t_nde_h1_sway.nim \
        2>&1 | tee test-logs/unit_nde_h1_sway.log

# NDE-G1 native GNOME compositor package unit tests.
# Exercises spec'd materializeGnome — /etc/gdm3/custom.conf INI with
# configurable [daemon] keys (autoLogin + autoLoginUser +
# waylandSession + disableInitialSetup propagate to rendered content
# + content-addressed store path) + /etc/ld.so.conf.d/00-reproos-linux.conf
# libpaths managedBlock contribution (NDE-spec-block triple-form
# sentinel scope=system, packageName=gnome, blockId=libpaths,
# priority=500 compositor sort key) + /usr/lib/systemd/system/gdm.service
# Type=notify display-manager unit (cascade-G fix; R9 systemd 257.9
# dropped /lib/systemd/system/ from UnitPath) + /etc/wayland-sessions/
# gnome.desktop XDG session entry. Naming decision: packageName="gnome"
# (NOT sway / plasma / hyprland — sentinel regression guards
# encoded in the sentinel test).
unit_nde_g1_gnome:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde_g1_gnome \
        --out:build/test-bin/t_nde_g1_gnome \
        libs/repro_dsl_stdlib/tests/t_nde_g1_gnome.nim \
        2>&1 | tee test-logs/unit_nde_g1_gnome.log

# NDE-K1 native KDE Plasma compositor package unit tests.
# Exercises spec'd materializePlasma — /etc/sddm.conf INI with
# configurable [Autologin]/[General] keys (sddmAutoLogin +
# sddmAutoLoginUser + waylandSession propagate to rendered content
# + content-addressed store path; spec NDE-K1 acceptance literal:
# sddmAutoLogin toggle re-keys only /etc/sddm.conf) +
# /etc/ld.so.conf.d/00-reproos-linux.conf libpaths managedBlock
# contribution (NDE-spec-block triple-form sentinel scope=system,
# packageName=plasma (NOT sway/gnome/hyprland — sentinel regression
# guards), blockId=libpaths, priority=500 compositor sort key, 5
# bundle pins: kwin + plasma-workspace + plasma-desktop +
# kf5-frameworks + qt5-base) + /usr/lib/systemd/system/sddm.service
# Type=simple display-manager unit at cascade-G path (ExecStart=
# /usr/bin/sddm, WantedBy=graphical.target, Requires=dbus.service)
# + /etc/wayland-sessions/plasma.desktop XDG session entry (Name=
# "Plasma (Wayland)", Exec=/usr/bin/startplasma-wayland,
# Type=Application, DesktopNames=KDE) + /etc/pipewire/pipewire.conf
# daemon config (pipewireEnabled propagates ENABLED/DISABLED
# branches; both re-key the output).
unit_nde_k1_plasma:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_nde_k1_plasma \
        --out:build/test-bin/t_nde_k1_plasma \
        libs/repro_dsl_stdlib/tests/t_nde_k1_plasma.nim \
        2>&1 | tee test-logs/unit_nde_k1_plasma.log

# NDEM1 native reproos-desktop system-level package unit tests.
# MAJOR integration milestone: composes NDE-H1 sway + NDE-G1 gnome +
# NDE-K1 plasma + the 4 foundation packages under a variant +
# configurable scheme. Exercises the spec'd
# materializeReproosDesktop: variant desktopKind (closure-affecting,
# multi-valued seq[DesktopKind]) + configurable activeAtBoot
# (activation-only, DesktopKind) + the validate: activeAtBoot in
# desktopKind constraint (raises EConfigViolation); the multi-
# contributor managedBlock merge on
# /etc/ld.so.conf.d/00-reproos-linux.conf with NDE-spec-block sort
# order (priority, packageName, blockId); the display-manager
# activation symlink intent at
# /etc/systemd/system/display-manager.service; the NixOS-style
# generation manifest content-addressed across BOTH variant and
# configurable. 14 unit tests covering: validate success +
# rejection, materializer rejection via EConfigViolation, variant
# closure differs, configurable swap leaves mergedLdConf identical
# but display-manager target differs, sort order (graphics-stack
# priority 100 first; compositors alphabetical), sentinel
# discipline, removing contributor leaves others byte-identical,
# idempotency, generationId variant + configurable separation,
# per-DesktopKind display-manager target, manifest contents,
# storePaths sorted.
unit_ndem1_reproos_desktop:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_ndem1_reproos_desktop \
        --out:build/test-bin/t_ndem1_reproos_desktop \
        libs/repro_dsl_stdlib/tests/t_ndem1_reproos_desktop.nim \
        2>&1 | tee test-logs/unit_ndem1_reproos_desktop.log

# NDEM2 native generation-log persistence + rollback unit tests.
# Exercises the spec'd manifest-level acceptance for NixOS-style
# generation switching (NDE-H2/G2/K2 boot-level tests remain blocked
# on .deb extraction + activation runtime). Validates: empty-log
# active() failure path, addGeneration entry + idempotency,
# activeGeneration newest-wins, rollback returns prior generation,
# single-entry rollback failure path, VARIANT switch produces
# different closure (storePaths differ), CONFIGURABLE switch produces
# identical closure but different activation (displayManagerSymlink
# target differs), lookupGeneration historical query,
# serializeGenerationLog determinism (byte-identity),
# deserializeGenerationLog round-trip + version-mismatch rejection,
# no-in-place-mutation byte-identity of historical manifest after
# subsequent appends, sortedByTimestamp sibling read view. 14 unit
# tests.
unit_ndem2_generation_log:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/unit_ndem2_generation_log \
        --out:build/test-bin/t_ndem2_generation_log \
        libs/repro_dsl_stdlib/tests/t_ndem2_generation_log.nim \
        2>&1 | tee test-logs/unit_ndem2_generation_log.log

e2e-debug-io-monitor:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --nimcache:build/nimcache/e2e-debug-io-monitor \
        --out:build/test-bin/e2e_debug_io_monitor_reads_monitor_depfile \
        tests/e2e/io-monitor/t_debug_io_monitor_reads_monitor_depfile.nim \
        2>&1 | tee test-logs/e2e-debug-io-monitor.log

e2e-macos-monitor-shim-event-taxonomy:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e-macos-monitor-shim-event-taxonomy \
        --out:build/test-bin/e2e_macos_monitor_shim_event_taxonomy \
        tests/e2e/macos-monitor/t_macos_monitor_shim_event_taxonomy.nim \
        2>&1 | tee test-logs/e2e-macos-monitor-shim-event-taxonomy.log

e2e_local_reprobuild_project_build:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_local_reprobuild_project_build \
        --out:build/test-bin/e2e_local_reprobuild_project_build \
        tests/e2e/local-build-engine/t_e2e_local_reprobuild_project_build.nim \
        2>&1 | tee test-logs/e2e_local_reprobuild_project_build.log

e2e_repro_watch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_watch \
        --out:build/test-bin/e2e_repro_watch \
        tests/e2e/watch/t_e2e_repro_watch.nim \
        2>&1 | tee test-logs/e2e_repro_watch.log

e2e_repro_develop_cmake_configure_and_build:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_develop_cmake_configure_and_build \
        --out:build/test-bin/e2e_repro_develop_cmake_configure_and_build \
        tests/e2e/cmake-develop/t_e2e_repro_develop_cmake.nim \
        2>&1 | tee test-logs/e2e_repro_develop_cmake_configure_and_build.log

e2e_repro_develop_cmake_tool_identity_changes_cache_key:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_develop_cmake_tool_identity_changes_cache_key \
        --out:build/test-bin/e2e_repro_develop_cmake_tool_identity_changes_cache_key \
        tests/e2e/cmake-develop/t_e2e_repro_develop_cmake.nim \
        2>&1 | tee test-logs/e2e_repro_develop_cmake_tool_identity_changes_cache_key.log

e2e_repro_develop_cmake_path_vs_nix_portability:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_develop_cmake_path_vs_nix_portability \
        --out:build/test-bin/e2e_repro_develop_cmake_path_vs_nix_portability \
        tests/e2e/cmake-develop/t_e2e_repro_develop_cmake.nim \
        2>&1 | tee test-logs/e2e_repro_develop_cmake_path_vs_nix_portability.log

e2e_reprobuild_generated_cmake_provider_suite:
    mkdir -p test-logs
    log="$(pwd)/test-logs/e2e_reprobuild_generated_cmake_provider_suite.log" && \
    cd ../reprobuild-cmake/build && \
        ctest --output-on-failure -R '^e2e_cmake_reprobuild_generated_feature_matrix$' \
        2>&1 | tee "$log"

e2e_reprobuild_cmake_m11_coverage_default:
    mkdir -p test-logs
    log="$(pwd)/test-logs/e2e_reprobuild_cmake_m11_coverage_default.log" && \
    cd ../reprobuild-cmake/build && \
        ctest --output-on-failure -R '^e2e_cmake_reprobuild_(compatibility_suite|generated_feature_matrix|real_project_matrix)$' \
        2>&1 | tee "$log"

e2e_reprobuild_cmake_m11_coverage_medium:
    mkdir -p test-logs
    log="$(pwd)/test-logs/e2e_reprobuild_cmake_m11_coverage_medium.log" && \
    cd ../reprobuild-cmake && \
        build/bin/cmake \
          -DCMAKE_COMMAND="$(pwd)/build/bin/cmake" \
          -DTEST_MODE=real_project_matrix \
          -DTEST_REAL_PROJECT_PROFILE=medium \
          -DTEST_BINARY_ROOT="$(pwd)/build/Tests/RunCMake/ReprobuildGenerator/m11-real-project-matrix-medium-just" \
          -DTEST_C_COMPILER="$$(cd build && bin/cmake -LA -N . | sed -n 's/^CMAKE_C_COMPILER:[^=]*=//p')" \
          -DTEST_CXX_COMPILER="$$(cd build && bin/cmake -LA -N . | sed -n 's/^CMAKE_CXX_COMPILER:[^=]*=//p')" \
          -DTEST_REPROBUILD_SOURCE_ROOT="$(cd ../reprobuild && pwd)" \
          -DTEST_REPROBUILD_REPO="$(cd ../reprobuild && pwd)" \
          -DTEST_REPROBUILD_REPRO="$(cd ../reprobuild && pwd)/build/bin/repro" \
          -DTEST_RUNQUOTAD="$(cd ../runquota && pwd)/build/bin/runquotad" \
          -P Tests/RunCMake/ReprobuildGenerator/e2e.cmake \
        2>&1 | tee "$log"

e2e_reprobuild_cmake_m11_coverage_nightly:
    mkdir -p test-logs
    log="$(pwd)/test-logs/e2e_reprobuild_cmake_m11_coverage_nightly.log" && \
    cd ../reprobuild-cmake && \
        build/bin/cmake \
          -DCMAKE_COMMAND="$(pwd)/build/bin/cmake" \
          -DTEST_MODE=real_project_matrix \
          -DTEST_REAL_PROJECT_PROFILE=nightly \
          -DTEST_BINARY_ROOT="$(pwd)/build/Tests/RunCMake/ReprobuildGenerator/m11-real-project-matrix-nightly-just" \
          -DTEST_C_COMPILER="$$(cd build && bin/cmake -LA -N . | sed -n 's/^CMAKE_C_COMPILER:[^=]*=//p')" \
          -DTEST_CXX_COMPILER="$$(cd build && bin/cmake -LA -N . | sed -n 's/^CMAKE_CXX_COMPILER:[^=]*=//p')" \
          -DTEST_REPROBUILD_SOURCE_ROOT="$(cd ../reprobuild && pwd)" \
          -DTEST_REPROBUILD_REPO="$(cd ../reprobuild && pwd)" \
          -DTEST_REPROBUILD_REPRO="$(cd ../reprobuild && pwd)/build/bin/repro" \
          -DTEST_RUNQUOTAD="$(cd ../runquota && pwd)/build/bin/runquotad" \
          -P Tests/RunCMake/ReprobuildGenerator/e2e.cmake \
        2>&1 | tee "$log"

lint:
    mkdir -p test-logs
    # The dev-shell honesty gate. Here rather than only in the suite for the
    # same reason as the case-count gate below: it reads .envrc and .direnv and
    # needs nothing compiled, and the failure it catches — a cached dev shell
    # built from a source that has since moved, or from a source behind the
    # revision flake.lock pins for it — is the failure that makes every OTHER
    # lint step below it report a fiction. First, for that reason.
    #
    # It is FIRST IN BYTES, not only in prose. This comment claimed the
    # position for a long time while the recipe ran the gate fourth, behind
    # check_nim_sources.sh — so the step whose output this paragraph calls
    # worthless without the gate ran a full compile sweep BEFORE it. That cost
    # an hour of wall clock and roughly seven thousand lines of cascade naming
    # repositories that were not at fault, where the gate answers in seconds
    # with one line naming the stale sibling. A rationale that the ordering
    # contradicts is worse than no rationale: it reads as though the question
    # had been settled. Keep this line immediately after `mkdir -p test-logs`,
    # and note that it is the step that TRUNCATES test-logs/lint.log (`tee`,
    # not `tee -a`) — whichever check runs first owns that.
    bash ./scripts/check_dev_shell_env.sh 2>&1 | tee test-logs/lint.log
    bash ./scripts/check_repo_requirements.sh 2>&1 | tee -a test-logs/lint.log
    bash ./scripts/check_nim_sources.sh 2>&1 | tee -a test-logs/lint.log
    # Directly after the `nim check` sweep, because it answers the question
    # that sweep cannot: `nim check` is per-module type checking for THIS
    # host, and a Linux-only `{.importc, header: "<sys/vfs.h>".}` binding
    # type-checks everywhere -- only the C compiler for the foreign target
    # ever rejects it. So a green sweep on Linux said nothing about whether
    # the engine still builds on a Mac, and a Mac that could not run
    # home-switch at all was how we found out. Generates C for --os:macosx
    # and --os:windows and refuses a Linux-only module in either closure,
    # then compiles the Windows C (syntax only) with the dev shell's
    # MinGW-w64 gcc, which is what rejects a POSIX-only binding, and the
    # macOS C with the host's compiler and macOS integer types, which is what
    # rejects a `size_t *` declared as `var uint`; no macOS or Windows
    # runner. A few minutes for both targets, most of it Nim's codegen;
    # the C stages take longer on a loaded host. See the script header.
    bash ./scripts/check_portable_engine_closure.sh 2>&1 | tee -a test-logs/lint.log
    # The host-side counterpart: library code that no entry point reaches is
    # compiled to C only by the tests that call it, hours into `just test`.
    # This compiles those test files (C compiler included, no link) so a C
    # error there fails here. It exists because t_execution_lease_confinement
    # stopped compiling under gcc 15 and nothing earlier noticed. See the
    # script header.
    bash ./scripts/check_host_c_compile_of_unreached_code.sh 2>&1 | tee -a test-logs/lint.log
    # The commit hook enters its dev shell through a profile, so the closure
    # this lint runs from -- the MinGW compiler above among it -- has a
    # permanent GC root and an automatic Nix GC cannot collect it mid-commit.
    # Wiring only (greps, no Nix): the behaviour test is in dev-shell-hooks.
    bash ./tests/test_dev_shell_entry_roots_its_closure.sh --wiring-only 2>&1 | tee -a test-logs/lint.log
    # The other closure a green sweep says nothing about: what an INSTALLED
    # reprobuild compiles against. The sweep reads the checkout; a release
    # archive carries only what stage_release_sources.sh copies, and v0.2.19
    # failed its release on a file the checkout had and the archive did not.
    # Stages share/repro into a scratch directory and type-checks against it
    # alone -- the release job's gate, without the build in front of it.
    bash ./scripts/release/check_staged_release_sources.sh 2>&1 | tee -a test-logs/lint.log
    bash ./scripts/check_ambient_execution.sh 2>&1 | tee -a test-logs/lint.log
    # A comment naming a superseded docs/user-guide/ page sends the next
    # contributor to edit a copy nobody reads; the published page under
    # docs/users/content/ goes stale. Pure grep, no build needed.
    bash ./scripts/check_superseded_doc_pointers.sh 2>&1 | tee -a test-logs/lint.log
    # A link `page.md#fragment` under docs/ must name a heading the page
    # produces on github.com. Ten user-guide links to the Mode 1 section used
    # an anchor its heading did not produce and opened the page at its top;
    # the docs/users site gate (`just check-links`) does not read these pages.
    # The test first, so a check that has lost its power cannot pass the tree.
    # Python only, under a second.
    python3 ./tests/unit/test_check_doc_anchors.py 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_doc_anchors.py 2>&1 | tee -a test-logs/lint.log
    # The generated user-docs regions (command tables, the `repro health`
    # check table, installer help, llms.txt) must match the sources they are
    # rendered from. Before this line only the docs build ran `--check`, so a
    # health check added to the engine without a row in the generator's table
    # landed on `agents` and broke the next docs build. Python only, seconds.
    python3 ./scripts/render_user_docs_generated.py --check 2>&1 | tee -a test-logs/lint.log
    # The private-reference ratchet, beside the pointer gate above because it
    # guards the same thing one level out: a comment that sends a public reader
    # somewhere they cannot go. This repository is public and its
    # project-management repository is not, so a reference to it explains
    # nothing. The existing ones are pinned per file in
    # scripts/private-pm-references-baseline.tsv as debt to burn down; a file's
    # count may fall (the baseline is rewritten smaller) but never rise. Pure
    # git grep over tracked files, no build needed.
    python3 ./scripts/check_private_pm_references.py 2>&1 | tee -a test-logs/lint.log
    # Its Markdown-link counterpart, and zero-tolerance rather than a ratchet:
    # a relative link that resolves outside this repository works only in a
    # checkout that has that sibling directory, and when the sibling is
    # private it points a public reader somewhere they cannot go. Link to a
    # public URL or state the fact in the document. Pure Python over tracked
    # Markdown, no build needed.
    python3 ./scripts/check_markdown_links_stay_in_repo.py 2>&1 | tee -a test-logs/lint.log
    # Its in-repository half: every relative link that stays inside this
    # repository must name a tracked path. Design documents copied here from
    # beside their planning documents kept links to files this repository
    # never held, dead for every reader. It shares the line above's Markdown
    # parser, so the two agree on what a link is. Pure Python over tracked
    # Markdown, no build needed.
    python3 ./scripts/check_markdown_link_targets.py 2>&1 | tee -a test-logs/lint.log
    # Distributed-Execution M7 (deployment-security-architecture.md CONF-1,
    # CONF-3, CONF-4): the worker unit carries the confinement floor (every
    # omission argued in the unit), its syscall additions are the derived
    # list, and `systemd-analyze security` stays under the committed
    # threshold. A source check plus an offline analysis — no build — so it
    # runs here; the Linux CI lint job is where the systemd-analyze half runs.
    bash ./scripts/check_daemon_worker_unit_confinement.sh 2>&1 | tee -a test-logs/lint.log
    # The "poEvalCommand is not a shell" gate. Same shape as the ambient
    # check above and for the same reason: it is a source scan, so it can
    # answer before anything is compiled. Five defects in one campaign came
    # from a shell operator inside a command string that Windows never gives
    # to a shell; see scripts/check_shell_command_strings.sh.
    bash ./scripts/check_shell_command_strings.sh 2>&1 | tee -a test-logs/lint.log
    # …and the proof that it still has the power it claims. Every exemption in
    # that scanner is a licence to ignore a real defect, so each is probed with
    # a complete, genuine instance and each documented blind spot is PINNED —
    # a blind spot cannot close silently and a closed one cannot re-open
    # silently. Runs here rather than in the suite for the same reason as the
    # gate itself: it compiles nothing.
    bash ./scripts/check_shell_command_strings.sh --self-test 2>&1 | tee -a test-logs/lint.log
    # The vacuous-case gate, sibling to the case-count gate below and for the
    # same reason: a source scan, no compiler, answers in seconds. It refuses
    # a test case whose only assertion is `check true` -- a shape that reports
    # [OK] and increments the pass count, so running the suite can never
    # surface it. See the script header for the 268-case incident that
    # motivated it.
    # Its baseline keys a case by source and title, read and scanned alike:
    # a title that ends in a blank is matched, and --write-baseline keeps a
    # row's written justification. The script's own functions on a scratch
    # baseline, under a second; the test first, as for the other gates.
    python3 ./tests/unit/test_check_vacuous_test_cases_baseline_titles.py 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_vacuous_test_cases.py 2>&1 | tee -a test-logs/lint.log
    # The bare-skip ratchet, immediately beside the vacuous-case gate because
    # the two guard opposite ends of the same property. That one refuses a case
    # that PRETENDS to have run; this one refuses a case that declines to run
    # and will not say why. Since #347, `completed_clean_runs()` records a suite
    # run as COMPLETE only when every case is a pass or a skip THAT CARRIES A
    # REASON, so one unexplained skip anywhere makes the whole run
    # unrecordable. Measured on dev: 1222 bare skips against 122 explained, so
    # the predicate is unsatisfiable today. Burning that down is separate work;
    # scripts/bare-skips-baseline.tsv pins the population so it cannot grow
    # while that happens. Source scan, no compiler, same cost class as its
    # neighbours.
    python3 ./scripts/check_bare_skips.py 2>&1 | tee -a test-logs/lint.log
    # Refuse a test source that declares a FIXED scratch path at module level
    # (`const TmpDir = "build/test-tmp/x"`). Every case runs as its own process,
    # concurrently with the binary's other cases, so such a path is shared
    # between them: one case's reset deletes what a sibling is still using, a
    # fixture compiled to a fixed output is relinked under a sibling executing
    # it. Each instance passed alone and failed only in full runs. No
    # allowlist; source scan, no compiler, same cost class as its neighbours.
    python3 ./scripts/check_fixed_test_scratch_dirs.py 2>&1 | tee -a test-logs/lint.log
    # Refuse test, benchmark or helper code that kills processes by name or
    # pattern (`pkill`, `pkill -f`, `killall`, `pgrep | xargs kill`, and the
    # Windows spellings). On a shared host a pattern also matches every
    # other session's process of the same shape: a fixed-path `pkill -f`
    # cleanup here stopped every concurrent run's nix helper, and committed
    # root scripts ran `pkill -f 'cmake.*reproos'` (reprobuild-pm issue
    # 2026-11-13). Self-test first, so a scanner that lost its power cannot
    # pass the tree. Source scan, no compiler, same cost class as its
    # neighbours.
    python3 ./scripts/check_pattern_kills.py --self-test 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_pattern_kills.py 2>&1 | tee -a test-logs/lint.log
    # Refuse a directory walk that hides a failure in a routine whose answer
    # decides what is deleted, overwritten or kept: `walkDir` yields nothing
    # for a directory it cannot open, which reads as "nothing is there". The
    # routines are named in scripts/deletion-deciding-routines.tsv. Self-test
    # first. Source scan, no compiler.
    python3 ./scripts/check_silent_directory_walks.py --self-test 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_silent_directory_walks.py 2>&1 | tee -a test-logs/lint.log
    # Refuse `Stream.readAll` on a child's output or error stream, in product,
    # tool, test and benchmark code: it stops at the first short read, which
    # on a Windows pipe is the writer pausing (`dotnet msbuild -getProperty`
    # was cut after 256 bytes, reprobuild-pm issue 2026-10-27; a test got the
    # first of its child's two lines, issue 2026-11-16). Read with
    # `drainStream`. Self-test first. Source scan, no compiler.
    python3 ./scripts/check_process_stream_readall.py --self-test 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_process_stream_readall.py 2>&1 | tee -a test-logs/lint.log
    # Refuse importing C's `environ` from <unistd.h> outside a branch that
    # macOS does not take: macOS's <unistd.h> does not declare it, and one
    # such declaration in the cargo plan edge broke every macOS build of the
    # engine. Read it through `_NSGetEnviron()` there. Self-test first.
    # Source scan, no compiler.
    python3 ./scripts/check_environ_import.py --self-test 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_environ_import.py 2>&1 | tee -a test-logs/lint.log
    # Refuse a case-sensitive copy of the inherited environment in a file
    # that names `PATH`: Windows names are case-insensitive and the inherited
    # one is spelled `Path`, so the child gets both and the `PATH` the caller
    # set can be the one it ignores (a `PATH` spy never ran and its spawn
    # counts read 0). Build the table with `repro_core/process_env`.
    # Self-test first. Source scan, no compiler.
    python3 ./scripts/check_env_table_copies.py --self-test 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_env_table_copies.py 2>&1 | tee -a test-logs/lint.log
    # Graph-Owned-Test-Artifacts M3: refuse a NEW test that compiles a helper
    # program in its own body instead of declaring a `repro.nim` build edge.
    # Source scan, no compiler, same class as the two gates above. It does NOT
    # flag a test for invoking `repro` -- the product runs compilers by design
    # and M3 says to preserve those tests; see the script header for how the
    # two are told apart, and scripts/test-body-helper-compilation-dispositions.tsv
    # for the reviewed baseline.
    python3 ./scripts/check_test_body_helper_compilation.py 2>&1 | tee -a test-logs/lint.log
    # HX-S-10: the HCR lane manifest against the tree. Same class as the
    # inventory gates at the end of this recipe -- a source scan, no compiler, seconds -- and here
    # for the same reason. What it refuses is an HCR gate added to ONE
    # platform's lane: every gate source in the tree must carry a row declaring
    # what all THREE platforms do with it. The census it holds the manifest to
    # is a live walk of `tests/`, not a list, so a new file cannot be invisible
    # to it (Verification-Harness-Traps.md Sec. 35).
    python3 ./scripts/check_hcr_lane_manifest.py --check 2>&1 | tee -a test-logs/lint.log
    # The version-literal gate, beside the vacuous-case and bare-skip gates
    # because it guards the same property from a third side: a case that
    # PRETENDS to have run, a case that declines to run, and -- this one -- a
    # case that runs and measures the wrong thing. It refuses an integer
    # literal standing in for a format version: a number poked into the
    # version word at byte 4/5, a hand-listed set of version numbers driving
    # such a poke, or a literal pinned against one, unless the line carries
    # `# version-literal-ok: <reason>`. Measured at ee229299f: SEVENTEEN
    # unannotated instances across seven files, ten of them live defects
    # and three of those a verbatim `[2, 3, 4, 5]` that had silently stopped
    # covering version 6 when the action-record epoch moved 6 -> 7. Source
    # scan, no compiler, seconds -- same cost class as its neighbours.
    python3 ./scripts/check_version_literals.py 2>&1 | tee -a test-logs/lint.log
    # ...and the proof it still has the power it claims, on the model of the
    # shell-command-strings self-test above. Every exemption is a licence to
    # ignore a real defect, so each shape is probed with an instance that
    # must be caught and each allowance with one that must not be.
    python3 ./scripts/check_version_literals.py --self-test 2>&1 | tee -a test-logs/lint.log
    # A gitRunPlain result's `.output` is git's stdout and stderr merged, so a
    # caller that parses it reads a stderr warning (`unable to find all
    # commit-graph files`, printed while git still exits 0 with the right
    # answer) as part of the answer. Parse sites read through
    # gitRunPlainQuery instead; this refuses a new parse of the merged
    # stream, and its self-test proves each refused shape is still caught.
    python3 ./scripts/check_git_run_plain_parses.py 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_git_run_plain_parses.py --self-test 2>&1 | tee -a test-logs/lint.log
    # package.nix's version literal against reprobuild.nimble. The flake check
    # nixpkgs-package-version-sync runs the same script, but `agents` has no CI
    # and nobody runs the whole flake check per commit: twice a version moved
    # in reprobuild.nimble alone (a bump, then a merge bringing a release in)
    # and the literal sat stale until a full flake check happened to look
    # (reprobuild-pm issue 2026-10-17). Reads two files, under a second.
    bash ./scripts/check_package_nix_version.sh 2>&1 | tee -a test-logs/lint.log
    # package.nix's source defaults mirror the flake.lock of the commit its
    # `src` names, except an input that commit's lock does not have yet: that
    # default mirrors THIS tree's flake.lock until the next release moves `src`.
    # `repro lock update` moves both locks and no default, so a pending one is
    # left behind with nothing to say so but the flake check
    # nixpkgs-package-src-sync, which nobody runs per commit (reprobuild-pm
    # issue 2026-10-31). Reads git and three files, no evaluation; the test
    # first, so a check that has lost its power cannot pass the tree.
    python3 ./tests/unit/test_package_nix_pending_sources.py 2>&1 | tee -a test-logs/lint.log
    # The A13 record classifier judges a record by its cell's gate, base and
    # builds, and a green record only when complete (reprobuild-pm issue
    # 2026-11-14-addon-a13-classifier-accepts-another-gates-record-and-an-
    # empty-green-one). Synthetic records, no VM, under a second.
    python3 ./tests/unit/test_addon_a13_classify.py 2>&1 | tee -a test-logs/lint.log
    python3 ./scripts/check_package_nix_pending_sources.py 2>&1 | tee -a test-logs/lint.log
    # Every attestation mutation row must still be able to NAME ITS SITE in
    # the tree. Same class as its neighbours -- a source scan, no compiler,
    # under a second -- and here because of what it catches, which nothing
    # else does. A row is applied by substring replacement and reverted in a
    # `finally`; when that revert does not happen the tree keeps the
    # REPLACEMENT, and a weakened check still passes. Case counts are
    # identical before and after, the suite is green, and the mutation
    # journal says RED because it attests to the tree at the moment the row
    # ran rather than to the tree being shipped. One such residue did ship
    # and was caught only by re-running the table against the delivered
    # tree; this makes that question cost a second instead of an afternoon.
    python3 ./tools/attestation-mutations/fixture_lifecycle_mutations.py --verify-rows 2>&1 | tee -a test-logs/lint.log
    python3 ./tools/attestation-mutations/cvm_emulator_mutations.py --verify-rows 2>&1 | tee -a test-logs/lint.log
    bash ./scripts/check_workflows.sh 2>&1 | tee -a test-logs/lint.log
    # The CI test job's ceiling and the suite's measured duration, held as a
    # checked pair: every step of ci.yml's `test` job carries a timeout above
    # its worst measured duration, `just test` pins run_tests.sh's backstops
    # below its step limit, and the steps fit the job limit -- so GitHub's
    # silent job ceiling is never the first limit to fire and a `cancelled`
    # is not mistaken for a verdict (reprobuild-pm issue 2026-09-30, the six-
    # hour ceiling). Reads one file, under a second; beside actionlint because
    # both grade the workflow.
    python3 ./scripts/check_ci_test_budget.py 2>&1 | tee -a test-logs/lint.log
    # The five suite-description gates, LAST, and that position is the point.
    # They hold tracked bookkeeping -- the case-count baseline, the inventory
    # entry set, the edge table -- to the tree, and bookkeeping goes stale
    # whenever anyone lands a test without regenerating it: the check can be
    # red through no fault of the change being linted. This recipe runs under
    # `bash -e`, so while they ran early a stale baseline aborted every audit
    # after them, and for five `dev` commits none of the audits that grade the
    # change itself ran at all (reprobuild-pm issue 2026-10-01). Behind
    # everything else they still fail the recipe; they no longer silence it.
    #
    # The suite case-count gate. Deliberately here and not only in the test
    # suite: it reads the sources and needs nothing compiled, so it is the
    # one coverage check that can answer before a six-hour build phase.
    python3 ./scripts/reprobuild_suite_inventory.py --check-static-case-counts 2>&1 | tee -a test-logs/lint.log
    # The suite ENTRY-SET gate, its sibling. Same mechanism, same cost class,
    # same reason for being here rather than in the suite: it is a source
    # scan. It holds the build-free half of the tracked inventory --
    # benchmarks/reports/reprobuild-suite-m0-inventory.json -- to the tree it
    # claims to describe. That document went stale six times while the TSV
    # above stayed current at every commit, and every one of the six was an
    # entry-set change this line refuses. It says nothing about the
    # catalog-derived half, which needs the build; see the flag's help text.
    python3 ./scripts/reprobuild_suite_inventory.py --check-inventory 2>&1 | tee -a test-logs/lint.log
    # The UNDECLARED-SOURCE gate, and the reason it is a third line rather
    # than a third assertion inside either of the two above: both of those
    # derive the set they compare from repro_tests.nim, so a test file that
    # was never enrolled is outside both by construction -- not reported as
    # missing, not reported at all -- and nothing builds or runs it either.
    # Measured at 6b3f6099: two such files (18 passing cases between them)
    # while every gate over the suite was green. This one walks the TREE.
    python3 ./scripts/reprobuild_suite_inventory.py --check-declared-sources 2>&1 | tee -a test-logs/lint.log
    # The SHAPE-PARITY gate, which is what stops the line above from being a
    # trap. That gate's rule and the edge generator's are one rule with two
    # implementations, in two languages; where they disagree, one of two
    # things is true, and both are bad: either the gate reports an orphan that
    # `nim r scripts/generate_test_edges.nim` cannot enrol -- a gate demanding
    # a fix the contributor cannot perform -- or a test is built and run that
    # the gate never audits. They agreed on the tree as it stood and on
    # nothing else. This compares them over a synthetic corpus of path SHAPES,
    # so the disagreement surfaces when the RULE is edited rather than when
    # the first file of a new shape lands on it.
    python3 ./scripts/reprobuild_suite_inventory.py --check-shape-parity 2>&1 | tee -a test-logs/lint.log
    # The ADDRESSABILITY-LEDGER gate, last of the suite-description gates and
    # for the same reason. It holds benchmarks/reports/ct-test-surface-
    # addressability.{json,md} to the inventory the lines above hold to the
    # tree: a source the ledger never measured, a disagreement computed against
    # another inventory, or a markdown figure the JSON no longer carries. It is
    # build-free; regenerating the ledger is not (it needs `ct-test`).
    python3 ./scripts/ct_test_surface_addressability.py --check 2>&1 | tee -a test-logs/lint.log
    # The canonical `reprobuild/dsl/<module>` re-export tree against the
    # standard library it is generated from. Same class as the suite gates
    # above -- a tracked artifact that is a pure function of the tree, red
    # whenever a stdlib module lands without `just regen-reprobuild-dsl-modules`
    # -- so it runs behind them for the same reason. Before it was here the
    # only check was one case inside a long integration test, and a stdlib
    # module added upstream left the tree stale with nothing to say so at
    # commit time. Reads two directory trees, no compiler, under a second.
    python3 ./scripts/generate_reprobuild_dsl_modules.py --check 2>&1 | tee -a test-logs/lint.log

format:
    bash ./scripts/format_sources.sh

fmt: format

# Regenerate the `reprobuild/dsl/<module>` re-export modules from the
# standard-library tree (libs/reprobuild/README.md).
regen-reprobuild-dsl-modules:
    python3 ./scripts/generate_reprobuild_dsl_modules.py

# Regenerate the five tracked artifacts that are functions of the tree:
# repro_tests.nim, scripts/reprobuild-test-shape-parity.tsv,
# scripts/reprobuild-suite-static-case-counts.tsv,
# benchmarks/reports/reprobuild-suite-m0-inventory-sources.json and
# benchmarks/reports/ct-test-surface-addressability.json (with the generated
# block of the .md beside it). Run it in the dev shell, which has `ct-test`.
#
# THIS IS HOW YOU RESOLVE A CONFLICT IN THEM. Those five paths are `-merge`
# in `.gitattributes` (read the block at the top of that file for why), so a
# merge, rebase or cherry-pick where both sides moved one of them stops with
# the path unmerged instead of text-merging a derived file into something no
# generator ever produced. There is nothing to resolve by hand: run this, then
# `git add` the five paths and the .md. The order matters -- the edge generator
# writes repro_tests.nim, both inventory writers read it, and the last step
# refuses to measure against a stale inventory.
#
# Not part of `just lint`, deliberately: lint CHECKS these (five gates, see
# the `lint` recipe) and a lint that silently rewrote them would turn every
# staleness into a no-op and leave nothing for the gates to catch.
regen-suite-artifacts:
    mkdir -p test-logs
    nim r scripts/generate_test_edges.nim 2>&1 | tee test-logs/regen-suite-artifacts.log
    python3 ./scripts/reprobuild_suite_inventory.py --write-static-case-counts 2>&1 | tee -a test-logs/regen-suite-artifacts.log
    python3 ./scripts/reprobuild_suite_inventory.py --write-inventory-sources 2>&1 | tee -a test-logs/regen-suite-artifacts.log
    python3 scripts/ct_test_surface_addressability.py 2>&1 | tee -a test-logs/regen-suite-artifacts.log

# The release step: move every version declaration, then record the
# managed-hook contract tokens this tree generates as release v<version>
# (scripts/release/managed_hook_release_records.sh). Both land in the release
# commit, which is the commit the tag names; the release pipeline refuses a tag
# whose record is missing or differs. Run it in the dev shell: recording
# compiles repro_cli_support (several minutes).
bump-version version:
    bash ./scripts/bump_version.sh {{version}}
    bash ./scripts/release/managed_hook_release_records.sh record v{{version}}

# Rebuild the managed-hook contract record of each release from its tag (all
# recorded releases when none is named) and fail on any difference, on a
# record whose tag is not an ancestor of HEAD, or on a release with no record.
# Each tag is compiled in its own dev shell: minutes per tag, ~5 GB each;
# REPRO_HOOK_RECORD_JOBS runs several at once.
check-managed-hook-release-records *tags:
    bash ./scripts/release/managed_hook_release_records.sh check {{tags}}

bench *args:
    mkdir -p bench-results test-logs
    bash ./scripts/collect-benchmark-metrics.sh {{args}} > bench-results/benchmark_results.json 2> >(tee test-logs/bench.log >&2)

bench-quick:
    just bench --quick

# Peer-Cache-BearSSL M5: opt-in 200-peer in-process simulation under
# tmTls with the real BearSSL TLS 1.2 record-layer pump engaged. The
# default sim run (no --tls-enabled) short-circuits the TLS wrap and
# still exercises real ECDSA-P256 sign + verify on the seeded
# AdvertiseV2 payload; this target is the explicit opt-in that pays
# the TLS-on-self-talk cost so the wrap is verified end-to-end.
bench-peer-cache-bearssl-tls:
    mkdir -p bench-results test-logs build/test-bin build/nimcache
    BEARSSL_SRC="${BEARSSL_SRC:-/tmp/m0-bearssl/nim-bearssl}" \
    nim c -r -d:release --hints:off \
        --nimcache:build/nimcache/repro-peer-cache-bearssl-tls \
        --out:build/test-bin/repro_peer_cache_sim_bearssl_tls \
        apps/repro-peer-cache-sim/repro_peer_cache_sim.nim \
        --trust-mode=tmTls --tls-enabled=true \
        --out=bench-results/peer-cache-bearssl-tls-demonstration.md \
        2>&1 | tee test-logs/bench-peer-cache-bearssl-tls.log

bench_reprobuild_core_mvp_performance *args:
    mkdir -p bench-results test-logs
    bash ./scripts/run-m23-benchmark.sh {{args}} 2> >(tee test-logs/bench_reprobuild_core_mvp_performance.log >&2)

bench_cmake_reprobuild_vs_ninja *args:
    mkdir -p bench-results test-logs
    bash ./scripts/run-cmake-generator-competitiveness-benchmark.sh \
        --profile default \
        --output bench-results/cmake-reprobuild-vs-ninja-default.json \
        {{args}} \
        2> >(tee test-logs/bench_cmake_reprobuild_vs_ninja.log >&2)

bench_cmake_reprobuild_vs_ninja_quick *args:
    mkdir -p bench-results test-logs
    bash ./scripts/run-cmake-generator-competitiveness-benchmark.sh \
        --profile quick \
        --output bench-results/cmake-reprobuild-vs-ninja-quick.json \
        {{args}} \
        2> >(tee test-logs/bench_cmake_reprobuild_vs_ninja_quick.log >&2)

bench_cmake_reprobuild_vs_ninja_medium *args:
    mkdir -p bench-results test-logs
    bash ./scripts/run-cmake-generator-competitiveness-benchmark.sh \
        --profile medium \
        --output bench-results/cmake-reprobuild-vs-ninja-medium.json \
        {{args}} \
        2> >(tee test-logs/bench_cmake_reprobuild_vs_ninja_medium.log >&2)

bench_cmake_cross_project_trycompile_reuse *args:
    mkdir -p bench-results test-logs
    bash ./scripts/run-cmake-generator-competitiveness-benchmark.sh \
        --cross-project-only \
        --cross-project-pair zlib:libuv \
        --output bench-results/cmake-cross-project-trycompile-reuse.json \
        {{args}} \
        2> >(tee test-logs/bench_cmake_cross_project_trycompile_reuse.log >&2)

e2e_reprobuild_mvp_acceptance:
    mkdir -p test-logs
    bash ./scripts/run-m24-acceptance.sh 2>&1 | tee test-logs/e2e_reprobuild_mvp_acceptance.log

integration-build-engine-api:
    mkdir -p test-logs build/test-bin build/nimcache
    cd ../runquota && just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration-build-engine-api \
        --out:build/test-bin/integration_build_engine_api_ready_queue \
        tests/integration/t_integration_build_engine_api_ready_queue.nim \
        2>&1 | tee test-logs/integration-build-engine-api.log

integration-dependency-reports:
    mkdir -p test-logs build/test-bin build/nimcache
    cd ../runquota && just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration-dependency-reports \
        --out:build/test-bin/integration_dependency_report_and_converter_paths \
        tests/integration/t_dependency_report_and_converter_paths.nim \
        2>&1 | tee test-logs/integration-dependency-reports.log

integration_scheduler_dependency_gathering_policies:
    mkdir -p test-logs build/test-bin build/nimcache
    cd ../runquota && just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_scheduler_dependency_gathering_policies \
        --out:build/test-bin/integration_scheduler_dependency_gathering_policies \
        tests/integration/t_integration_scheduler_dependency_gathering_policies.nim \
        2>&1 | tee test-logs/integration_scheduler_dependency_gathering_policies.log

integration_reprobuild_sessions_share_runquota:
    mkdir -p test-logs build/test-bin build/nimcache
    cd ../runquota && just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_reprobuild_sessions_share_runquota \
        --out:build/test-bin/integration_reprobuild_sessions_share_runquota \
        tests/integration/t_integration_reprobuild_sessions_share_runquota.nim \
        2>&1 | tee test-logs/integration_reprobuild_sessions_share_runquota.log

local-daemons-m0:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m0 \
        --out:build/test-bin/local_daemons_m0 \
        tests/integration/t_local_daemons_control_plane_m0.nim \
        2>&1 | tee test-logs/local-daemons-m0.log

local-daemons-m1:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m1 \
        --out:build/test-bin/local_daemons_m1 \
        tests/integration/t_local_daemons_control_plane_m1.nim \
        2>&1 | tee test-logs/local-daemons-m1.log

local-daemons-m2:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m2 \
        --out:build/test-bin/local_daemons_m2 \
        tests/integration/t_local_daemons_control_plane_m2.nim \
        2>&1 | tee test-logs/local-daemons-m2.log

local-daemons-m3:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m3 \
        --out:build/test-bin/local_daemons_m3 \
        tests/integration/t_local_daemons_control_plane_m3.nim \
        2>&1 | tee test-logs/local-daemons-m3.log

local-daemons-m4:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    cd ../runquota && just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m4 \
        --out:build/test-bin/local_daemons_m4 \
        tests/integration/t_local_daemons_control_plane_m4.nim \
        2>&1 | tee test-logs/local-daemons-m4.log

local-daemons-m5:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m5 \
        --out:build/test-bin/local_daemons_m5 \
        tests/integration/t_local_daemons_control_plane_m5.nim \
        2>&1 | tee test-logs/local-daemons-m5.log

local-daemons-m6:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m6 \
        --out:build/test-bin/local_daemons_m6 \
        tests/integration/t_local_daemons_control_plane_m6.nim \
        2>&1 | tee test-logs/local-daemons-m6.log

local-daemons-m7:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m7 \
        --out:build/test-bin/local_daemons_m7 \
        tests/integration/t_local_daemons_control_plane_m7.nim \
        2>&1 | tee test-logs/local-daemons-m7.log

local-daemons-m8:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m8 \
        --out:build/test-bin/local_daemons_m8 \
        tests/integration/t_local_daemons_control_plane_m8.nim \
        2>&1 | tee test-logs/local-daemons-m8.log

local-daemons-m10:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m10 \
        --out:build/test-bin/local_daemons_m10 \
        tests/integration/t_local_daemons_control_plane_m10.nim \
        2>&1 | tee test-logs/local-daemons-m10.log

local-daemons-m11:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/local-daemons-m11 \
        --out:build/test-bin/local_daemons_m11 \
        tests/integration/t_local_daemons_control_plane_m11.nim \
        2>&1 | tee test-logs/local-daemons-m11.log

store-daemon-m66-dev:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/store-daemon-m66-dev \
        --out:build/test-bin/store_daemon_m66_dev \
        tests/integration/t_store_daemon_m66_dev.nim \
        2>&1 | tee test-logs/store-daemon-m66-dev.log

integration_daemon_nix_and_tarball_realize:
    mkdir -p test-logs build/test-bin build/nimcache
    just build
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_daemon_nix_and_tarball_realize \
        --out:build/test-bin/integration_daemon_nix_and_tarball_realize \
        tests/integration/t_integration_daemon_nix_and_tarball_realize.nim \
        2>&1 | tee test-logs/integration_daemon_nix_and_tarball_realize.log

integration_hcr_reference_corpus_and_object_inputs:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_reference_corpus_and_object_inputs \
        --out:build/test-bin/integration_hcr_reference_corpus_and_object_inputs \
        tests/integration/t_integration_hcr_reference_corpus_and_object_inputs.nim \
        2>&1 | tee test-logs/integration_hcr_reference_corpus_and_object_inputs.log

integration_hcr_linkgraph_relocation_classification:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linkgraph_relocation_classification \
        --out:build/test-bin/integration_hcr_linkgraph_relocation_classification \
        tests/integration/t_integration_hcr_linkgraph_relocation_classification.nim \
        2>&1 | tee test-logs/integration_hcr_linkgraph_relocation_classification.log

e2e_hcr_in_target_link_and_trampoline:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_in_target_link_and_trampoline \
        --out:build/test-bin/e2e_hcr_in_target_link_and_trampoline \
        tests/e2e/hcr-direct-linker/t_e2e_hcr_in_target_link_and_trampoline.nim \
        2>&1 | tee test-logs/e2e_hcr_in_target_link_and_trampoline.log

integration_hcr_linux_cf_protection_sled_layout:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_cf_protection_sled_layout \
        --out:build/test-bin/integration_hcr_linux_cf_protection_sled_layout \
        tests/integration/t_integration_hcr_linux_cf_protection_sled_layout.nim \
        2>&1 | tee test-logs/integration_hcr_linux_cf_protection_sled_layout.log

unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions \
        --out:build/test-bin/unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions \
        tests/unit/t_unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions.nim \
        2>&1 | tee test-logs/unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions.log

# HLX-M9 — a text page the provider could not restore to PROT_READ|PROT_EXEC
# is now reported on the `patchApplied` frame instead of dying in a process
# static. Two arms of ONE binary separated by ONE environment variable, and
# the agent's flag is corroborated against `/proc/self/maps`, which the kernel
# writes and the agent never touches.
e2e_hcr_linux_text_left_writable_reaches_the_wire:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_text_left_writable_reaches_the_wire \
        --out:build/test-bin/e2e_hcr_linux_text_left_writable_reaches_the_wire \
        tests/e2e/hcr-linux-hardening/t_e2e_hcr_linux_text_left_writable_reaches_the_wire.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_text_left_writable_reaches_the_wire.log

# HLX-M8 -- `repro hcr prepare-object` expands SHF_COMPRESSED `.debug_*` on
# ELF, so an ordinary `gcc(debug3 = true)` edge produces a registerable
# debugObjectPayload without a per-edge `-gz=none`. The expansion is
# cross-checked against `objcopy --decompress-debug-sections`, an independent
# producer, and then driven end to end over a real agent socket.
e2e_hcr_linux_prepare_object_expands_compressed_debug_sections:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_prepare_object_expands_compressed_debug_sections \
        --out:build/test-bin/e2e_hcr_linux_prepare_object_expands_compressed_debug_sections \
        tests/e2e/hcr-linux-prepare/t_e2e_hcr_linux_prepare_object_expands_compressed_debug_sections.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_prepare_object_expands_compressed_debug_sections.log

# HLX-M8 -- a Phase I (debugger/unwinder registration) refusal happens AFTER
# the commit, so the code is live. It is reported as `patchApplied` carrying
# `registrationDegraded` and a NAMED diagnostic, not as `patchFailed`. Two arms
# of one binary separated by one payload.
integration_hcr_linux_phase_i_refusal_reports_an_applied_patch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_phase_i_refusal_reports_an_applied_patch \
        --out:build/test-bin/integration_hcr_linux_phase_i_refusal_reports_an_applied_patch \
        tests/e2e/hcr-linux-prepare/t_integration_hcr_linux_phase_i_refusal_reports_an_applied_patch.nim \
        2>&1 | tee test-logs/integration_hcr_linux_phase_i_refusal_reports_an_applied_patch.log

# HLX-M9 -- the agent-start probe performs a complete text page replacement
# (design §5.1/§5.2). Under a real prctl(PR_SET_MDWE, PR_MDWE_REFUSE_EXEC_GAIN)
# the memfd backing still publishes; with it disabled the anonymous fallback is
# refused and the host is refused DURING NEGOTIATION, with a diagnostic naming
# the blocking policy (read from PR_GET_MDWE, not guessed).
integration_hcr_linux_hardened_host_refuses_at_negotiation:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_hardened_host_refuses_at_negotiation \
        --out:build/test-bin/integration_hcr_linux_hardened_host_refuses_at_negotiation \
        tests/e2e/hcr-linux-hardening/t_integration_hcr_linux_hardened_host_refuses_at_negotiation.nim \
        2>&1 | tee test-logs/integration_hcr_linux_hardened_host_refuses_at_negotiation.log

integration_hcr_patch_channel_admits_only_this_users_peer:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_patch_channel_admits_only_this_users_peer \
        --out:build/test-bin/integration_hcr_patch_channel_admits_only_this_users_peer \
        tests/e2e/hcr-linux-hardening/t_integration_hcr_patch_channel_admits_only_this_users_peer.nim \
        2>&1 | tee test-logs/integration_hcr_patch_channel_admits_only_this_users_peer.log

# HLX-M9 -- provider-owned code pages (patch bodies, island pages) are a
# memfd_create dual mapping: the exec view is MAP_PRIVATE|PROT_READ|PROT_EXEC
# and never writable, and a page that takes no more writes gets F_SEAL_WRITE.
# Measured against the anonymous mechanism on ONE binary, with and without a
# real prctl(PR_SET_MDWE), and the seal is asserted as the KERNEL's answer.
integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings \
        --out:build/test-bin/integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings \
        tests/e2e/hcr-linux-hardening/t_integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings.nim \
        2>&1 | tee test-logs/integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings.log

e2e_hcr_linux_x86_64_single_threaded_direct_patch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_x86_64_single_threaded_direct_patch \
        --out:build/test-bin/e2e_hcr_linux_x86_64_single_threaded_direct_patch \
        tests/e2e/hcr-linux-direct/t_e2e_hcr_linux_x86_64_single_threaded_direct_patch.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_x86_64_single_threaded_direct_patch.log

# A re-patch's code-patch event reports the word its store replaced (generation
# N's jump), not the original window (reprobuild-pm issues/2026-11-15-hcr-code-
# patch-event-reports-generation-0-as-the-word-a-re-patch-replaced.md).
e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word \
        --out:build/test-bin/e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word \
        tests/e2e/hcr-linux-direct/t_e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word.log

# HCR-Overview §4.3.1 — the wire request names a `static` patch target by its
# SymbolRef (binding + governing STT_FILE), and the agent's qualified lookup
# patches the right one of two same-named definitions; a qualified miss is
# final. Before this, a bare-name request was refused `elf-symbol-ambiguous`
# and a miss was retried by `changedFunctions[0]`, patching an unrelated global.
e2e_hcr_linux_wire_request_names_static_target_by_translation_unit:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_wire_request_names_static_target_by_translation_unit \
        --out:build/test-bin/e2e_hcr_linux_wire_request_names_static_target_by_translation_unit \
        tests/e2e/hcr-linux-wire-ref/t_e2e_hcr_linux_wire_request_names_static_target_by_translation_unit.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_wire_request_names_static_target_by_translation_unit.log

# HLX-M2 — a function inside a `dlopen`ed shared library is patched.
# Campaign: reprobuild-specs/HCR-Linux-ELF-Provider.milestones.org, HLX-M2.
# Carries its own falsifier arm, which rebuilds the provider with the pre-M2
# main-executable-only sled reach and must go red.
e2e_hcr_linux_shared_library_sled_patch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_shared_library_sled_patch \
        --out:build/test-bin/e2e_hcr_linux_shared_library_sled_patch \
        tests/e2e/hcr-linux-shared/t_e2e_hcr_linux_shared_library_sled_patch.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_shared_library_sled_patch.log

# HLX-M2 — a body deliberately mapped beyond +/-2 GiB is reached through a
# 14-byte island, and the published store is still one 5-byte `E9 rel32`.
e2e_hcr_linux_far_target_island_patch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_far_target_island_patch \
        --out:build/test-bin/e2e_hcr_linux_far_target_island_patch \
        tests/e2e/hcr-linux-far/t_e2e_hcr_linux_far_target_island_patch.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_far_target_island_patch.log

# HLX-M2 — an exhausted +/-2 GiB region refuses by name and never widens the
# published store to a 13- or 14-byte in-text write.
integration_hcr_linux_prepare_failure_leaves_process_byte_identical:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_prepare_failure_leaves_process_byte_identical \
        --out:build/test-bin/integration_hcr_linux_prepare_failure_leaves_process_byte_identical \
        tests/e2e/hcr-linux-txn/t_integration_hcr_linux_prepare_failure_leaves_process_byte_identical.nim \
        2>&1 | tee test-logs/integration_hcr_linux_prepare_failure_leaves_process_byte_identical.log

integration_hcr_linux_repeated_patch_of_same_function:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_repeated_patch_of_same_function \
        --out:build/test-bin/integration_hcr_linux_repeated_patch_of_same_function \
        tests/e2e/hcr-linux-txn/t_integration_hcr_linux_repeated_patch_of_same_function.nim \
        2>&1 | tee test-logs/integration_hcr_linux_repeated_patch_of_same_function.log

integration_hcr_linux_commit_failure_rolls_back_published_sites:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_commit_failure_rolls_back_published_sites \
        --out:build/test-bin/integration_hcr_linux_commit_failure_rolls_back_published_sites \
        tests/e2e/hcr-linux-txn/t_integration_hcr_linux_commit_failure_rolls_back_published_sites.nim \
        2>&1 | tee test-logs/integration_hcr_linux_commit_failure_rolls_back_published_sites.log

# A failed re-patch commit rolls back to the previous generation, never to the
# original (reprobuild-pm issues/2026-11-12-transaction-rollback-restores-
# generation-0-silently-reverting-earlier-committed-patches.md).
integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation \
        --out:build/test-bin/integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation \
        tests/e2e/hcr-linux-txn/t_integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation.nim \
        2>&1 | tee test-logs/integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation.log

# HLX-M8 — the rb_hcr_* application ABI.
integration_hcr_linux_managed_type_layout_change_lifecycle:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_managed_type_layout_change_lifecycle \
        --out:build/test-bin/integration_hcr_linux_managed_type_layout_change_lifecycle \
        tests/e2e/hcr-linux-rbhcr/t_integration_hcr_linux_managed_type_layout_change_lifecycle.nim \
        2>&1 | tee test-logs/integration_hcr_linux_managed_type_layout_change_lifecycle.log

integration_hcr_linux_rejected_patch_never_fires_before_reload:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_rejected_patch_never_fires_before_reload \
        --out:build/test-bin/integration_hcr_linux_rejected_patch_never_fires_before_reload \
        tests/e2e/hcr-linux-rbhcr/t_integration_hcr_linux_rejected_patch_never_fires_before_reload.nim \
        2>&1 | tee test-logs/integration_hcr_linux_rejected_patch_never_fires_before_reload.log

integration_hcr_linux_late_load_failure_still_reaches_after_reload:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_late_load_failure_still_reaches_after_reload \
        --out:build/test-bin/integration_hcr_linux_late_load_failure_still_reaches_after_reload \
        tests/e2e/hcr-linux-rbhcr/t_integration_hcr_linux_late_load_failure_still_reaches_after_reload.nim \
        2>&1 | tee test-logs/integration_hcr_linux_late_load_failure_still_reaches_after_reload.log

e2e_hcr_linux_isonim_shim_against_real_agent:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_isonim_shim_against_real_agent \
        --out:build/test-bin/e2e_hcr_linux_isonim_shim_against_real_agent \
        tests/e2e/hcr-linux-rbhcr/t_e2e_hcr_linux_isonim_shim_against_real_agent.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_isonim_shim_against_real_agent.log

# HLX-M8 — the platform-neutral half of the same ABI. Unlike the four targets
# above this one carries no `when defined(linux)` arm: it compiles the
# production agent translation unit into the test binary, spawns that binary as
# its own target over the real agent socket, and asserts only what
# HCR-Overview.md §13 and Patch-Loading-Lifecycle.md §3.1/§3.3/§3.4 say on every
# host. It is the coverage the macOS arm inherits.
hcr_rb_application_abi_contract:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/hcr_rb_application_abi_contract \
        --out:build/test-bin/hcr_rb_application_abi_contract \
        tests/e2e/hcr-portable-rbhcr/t_hcr_rb_application_abi_contract.nim \
        2>&1 | tee test-logs/hcr_rb_application_abi_contract.log

integration_hcr_linux_island_exhaustion_refuses:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_island_exhaustion_refuses \
        --out:build/test-bin/integration_hcr_linux_island_exhaustion_refuses \
        tests/e2e/hcr-linux-far/t_integration_hcr_linux_island_exhaustion_refuses.nim \
        2>&1 | tee test-logs/integration_hcr_linux_island_exhaustion_refuses.log

# HLX-M5 — a backtrace through a patched function is correct, under REAL GDB
# and REAL LLDB and through the process's own unwinder. The negative control is
# the same patch with registration disabled; the positive control is the
# unpatched chain. `gdb` and `lldb` come from this repo's dev shell (flake.nix);
# a missing one FAILS the gate rather than skipping it.
e2e_hcr_linux_backtrace_through_patched_function:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_backtrace_through_patched_function \
        --out:build/test-bin/e2e_hcr_linux_backtrace_through_patched_function \
        tests/e2e/hcr-linux-unwind/t_e2e_hcr_linux_backtrace_through_patched_function.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_backtrace_through_patched_function.log

# HLX-M5 / HLX-OQ-4 — the `__register_frame` ABI is MEASURED, not guessed. Six
# real binaries: {libgcc, LLVM libunwind} x {healthy, whole-section-first,
# no-verify}. LLVM's libunwind comes from REPRO_HCR_LLVM_LIBUNWIND (flake.nix).
integration_hcr_linux_register_frame_abi_detection:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_register_frame_abi_detection \
        --out:build/test-bin/integration_hcr_linux_register_frame_abi_detection \
        tests/e2e/hcr-linux-unwind/t_integration_hcr_linux_register_frame_abi_detection.nim \
        2>&1 | tee test-logs/integration_hcr_linux_register_frame_abi_detection.log

# HLX-M5 — real GDB accepts the ELF ET_REL symfile and resolves source lines
# inside the patched body; rollback unregisters it; and the C agent is the ONE
# owner of `__jit_debug_descriptor` (proved by linking, falsified by putting
# the second definition back and watching the link refuse).
integration_hcr_linux_jit_symfile_accepted_by_gdb:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_jit_symfile_accepted_by_gdb \
        --out:build/test-bin/integration_hcr_linux_jit_symfile_accepted_by_gdb \
        tests/e2e/hcr-linux-unwind/t_integration_hcr_linux_jit_symfile_accepted_by_gdb.nim \
        2>&1 | tee test-logs/integration_hcr_linux_jit_symfile_accepted_by_gdb.log

# GDH-M4 — a session serves more than one reload.
# Campaign: codetracer-specs/Planned-Features/
#           GDScript-Hot-Reload-Multi-Version-Sources.milestones.org
# Four gates (two named + their two control arms) and four falsifier arms,
# each of which must go red in the gate it is aimed at. The runner drives a
# real host process linking the production C agent over a real Unix socket.
e2e_gdh4_source_reload_gates:
    mkdir -p test-logs
    bash ./tests/e2e/hcr-source-reload/run_gdh4_gates.sh \
        2>&1 | tee test-logs/e2e_gdh4_source_reload_gates.log

integration_hcr_linux_elf_symbol_resolution:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_elf_symbol_resolution \
        --out:build/test-bin/integration_hcr_linux_elf_symbol_resolution \
        tests/integration/t_integration_hcr_linux_elf_symbol_resolution.nim \
        2>&1 | tee test-logs/integration_hcr_linux_elf_symbol_resolution.log

integration_hcr_linux_build_id_mismatch_refused:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_build_id_mismatch_refused \
        --out:build/test-bin/integration_hcr_linux_build_id_mismatch_refused \
        tests/integration/t_integration_hcr_linux_build_id_mismatch_refused.nim \
        2>&1 | tee test-logs/integration_hcr_linux_build_id_mismatch_refused.log

integration_hcr_linux_elf_object_parsing_and_patch_plan:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_elf_object_parsing_and_patch_plan \
        --out:build/test-bin/integration_hcr_linux_elf_object_parsing_and_patch_plan \
        tests/integration/t_integration_hcr_linux_elf_object_parsing_and_patch_plan.nim \
        2>&1 | tee test-logs/integration_hcr_linux_elf_object_parsing_and_patch_plan.log

integration_hcr_linux_patch_body_with_unapplied_relocations_is_refused:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_patch_body_with_unapplied_relocations_is_refused \
        --out:build/test-bin/integration_hcr_linux_patch_body_with_unapplied_relocations_is_refused \
        tests/integration/t_integration_hcr_linux_patch_body_with_unapplied_relocations_is_refused.nim \
        2>&1 | tee test-logs/integration_hcr_linux_patch_body_with_unapplied_relocations_is_refused.log

integration_hcr_linux_static_local_symbol_ambiguity_refused:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_static_local_symbol_ambiguity_refused \
        --out:build/test-bin/integration_hcr_linux_static_local_symbol_ambiguity_refused \
        tests/integration/t_integration_hcr_linux_static_local_symbol_ambiguity_refused.nim \
        2>&1 | tee test-logs/integration_hcr_linux_static_local_symbol_ambiguity_refused.log

e2e_hcr_direct_patch_debug_unwind_replay:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_direct_patch_debug_unwind_replay \
        --out:build/test-bin/e2e_hcr_direct_patch_debug_unwind_replay \
        tests/e2e/hcr-debug-unwind/t_e2e_hcr_direct_patch_debug_unwind_replay.nim \
        2>&1 | tee test-logs/e2e_hcr_direct_patch_debug_unwind_replay.log

# ---------------------------------------------------------------------------
# HX-S-10 — the thirteen HCR gates that had NO just target.
#
# Before this block the HCR family had 33 addressable targets and 46 gate
# sources. The other thirteen were built and run only by the whole-suite `just
# test`, which means a per-platform lane could not invoke them at all, and the
# two that print `[SKIPPED]` off-platform -- `t_hcr_agent_process_target` and
# `t_hcr_watch_inference` -- were invisible to anything smaller than the full
# suite. `scripts/hcr-lane-manifest.tsv` declares what each of the three
# platforms does with every one of the 46; these recipes are what lets a lane
# actually address them.
#
# The recipes are deliberately the SAME SHAPE as the 33 above -- `nim c -r`
# with a per-target nimcache, out path and tee'd log -- so a reader does not
# have to learn a second convention, and so the lane's marker parsing sees the
# same output format everywhere.
# ---------------------------------------------------------------------------

unit_hcr_agent_coordinator:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_agent_coordinator \
        --out:build/test-bin/unit_hcr_agent_coordinator \
        tests/unit/t_hcr_agent_coordinator.nim \
        2>&1 | tee test-logs/unit_hcr_agent_coordinator.log

unit_hcr_agent_endpoint:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_agent_endpoint \
        --out:build/test-bin/unit_hcr_agent_endpoint \
        tests/unit/t_hcr_agent_endpoint.nim \
        2>&1 | tee test-logs/unit_hcr_agent_endpoint.log

unit_hcr_agent_ipc:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_agent_ipc \
        --out:build/test-bin/unit_hcr_agent_ipc \
        tests/unit/t_hcr_agent_ipc.nim \
        2>&1 | tee test-logs/unit_hcr_agent_ipc.log

unit_hcr_agent_protocol:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_agent_protocol \
        --out:build/test-bin/unit_hcr_agent_protocol \
        tests/unit/t_hcr_agent_protocol.nim \
        2>&1 | tee test-logs/unit_hcr_agent_protocol.log

unit_hcr_agent_runtime:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_agent_runtime \
        --out:build/test-bin/unit_hcr_agent_runtime \
        tests/unit/t_hcr_agent_runtime.nim \
        2>&1 | tee test-logs/unit_hcr_agent_runtime.log

unit_hcr_dispatch_c_smoke:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_dispatch_c_smoke \
        --out:build/test-bin/unit_hcr_dispatch_c_smoke \
        tests/unit/t_hcr_dispatch_c_smoke.nim \
        2>&1 | tee test-logs/unit_hcr_dispatch_c_smoke.log

unit_hcr_gnu_dwarf_attributes:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_gnu_dwarf_attributes \
        --out:build/test-bin/unit_hcr_gnu_dwarf_attributes \
        tests/unit/t_hcr_gnu_dwarf_attributes.nim \
        2>&1 | tee test-logs/unit_hcr_gnu_dwarf_attributes.log

# `t_hcr_agent_process_target` is the first of the two gates HX-S-10 names as
# reading green while doing nothing. It is macOS-arm64 only and carries the
# codesign workaround flags `repro_tests.nim` records for it; those flags are
# emitted here only on Darwin, because binutils-ld refuses `-segprot` outright
# (the same reason `repro.nim` gates them on `when defined(macosx)`).
unit_hcr_agent_process_target:
    mkdir -p test-logs build/test-bin build/nimcache
    if [ "$(uname -s)" = "Darwin" ]; then extra="--passC:-fpatchable-function-entry=16,0 --passL:-Wl,-segprot,__HCR,rwx,rwx"; else extra=""; fi; nim c -r --threads:on $extra --nimcache:build/nimcache/unit_hcr_agent_process_target --out:build/test-bin/unit_hcr_agent_process_target tests/unit/t_hcr_agent_process_target.nim 2>&1 | tee test-logs/unit_hcr_agent_process_target.log

# The second of the two. macOS-arm64 only; declared `unsupported` for the Linux
# and Windows lanes in scripts/hcr-lane-manifest.tsv.
unit_hcr_watch_inference:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/unit_hcr_watch_inference \
        --out:build/test-bin/unit_hcr_watch_inference \
        tests/unit/t_hcr_watch_inference.nim \
        2>&1 | tee test-logs/unit_hcr_watch_inference.log

# The three `tests/e2e/hcr-watch/` gates. HX-S-10 deliverable 4 decides what
# they become: they are declared macOS-arm64-only in the lane manifest rather
# than split, because each one's body is a single `repro watch` session whose
# every assertion is about the macOS direct-HCR path -- there is no
# platform-neutral half to lift out. They additionally need `build/bin/repro`
# on PATH (`requiresReproBinary: true` in repro_tests.nim), so the macOS lane
# must run `just build` before `scripts/run_hcr_lane.sh`.
e2e_hcr_watch_inference:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_watch_inference \
        --out:build/test-bin/e2e_hcr_watch_inference \
        tests/e2e/hcr-watch/t_e2e_hcr_watch_inference.nim \
        2>&1 | tee test-logs/e2e_hcr_watch_inference.log

e2e_repro_watch_hcr_multi_target_independent_patches:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_watch_hcr_multi_target_independent_patches \
        --out:build/test-bin/e2e_repro_watch_hcr_multi_target_independent_patches \
        tests/e2e/hcr-watch/t_e2e_repro_watch_hcr_multi_target_independent_patches.nim \
        2>&1 | tee test-logs/e2e_repro_watch_hcr_multi_target_independent_patches.log

e2e_repro_watch_hcr_one_target_agent_inject_failure:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_watch_hcr_one_target_agent_inject_failure \
        --out:build/test-bin/e2e_repro_watch_hcr_one_target_agent_inject_failure \
        tests/e2e/hcr-watch/t_e2e_repro_watch_hcr_one_target_agent_inject_failure.nim \
        2>&1 | tee test-logs/e2e_repro_watch_hcr_one_target_agent_inject_failure.log

e2e_repro_watch_refuses_an_over_long_hcr_agent_socket:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_watch_refuses_an_over_long_hcr_agent_socket \
        --out:build/test-bin/e2e_repro_watch_refuses_an_over_long_hcr_agent_socket \
        tests/e2e/hcr-watch/t_repro_watch_refuses_an_over_long_hcr_agent_socket.nim \
        2>&1 | tee test-logs/e2e_repro_watch_refuses_an_over_long_hcr_agent_socket.log

# The one gate in the family with a genuinely mixed body: a structural case
# that runs on every host and an engine case that is macOS-arm64 only. The lane
# manifest declares it `run:1+skip:1` on Linux and Windows, which is the only
# cell form that admits a skip at all -- and it admits it only if the skipped
# case prints a loud UNSUPPORTED naming the lane that does cover it.
integration_b4_hcr_flags_in_repro_tests:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_b4_hcr_flags_in_repro_tests \
        --out:build/test-bin/integration_b4_hcr_flags_in_repro_tests \
        tests/integration/t_b4_hcr_flags_in_repro_tests.nim \
        2>&1 | tee test-logs/integration_b4_hcr_flags_in_repro_tests.log

# HX-S-10 — the three platform lanes over the HCR gate family. Each one refuses
# a zero-case result, a `[SKIPPED]` the manifest did not declare, and a case
# count below the measured per-platform floor. See scripts/run_hcr_lane.sh.
hcr_lane_linux:
    bash ./scripts/run_hcr_lane.sh --platform linux-x86_64 --verify-unsupported

hcr_lane_macos:
    bash ./scripts/run_hcr_lane.sh --platform macos-arm64 --verify-unsupported

hcr_lane_windows:
    bash ./scripts/run_hcr_lane.sh --platform windows-x86_64 --verify-unsupported

# The two gates that PROVE the lanes. The first is the static one -- three
# lanes exist and each invokes the family. The second is the dynamic one -- a
# zero-case result, an undeclared skip and a below-floor count each redden a
# real lane, measured against real gate output rather than asserted.
integration_hx_s10_each_platform_lane_executes_the_reprobuild_hcr_family *args:
    mkdir -p test-logs
    bash tests/integration/test_hx_s10_each_platform_lane_executes_the_reprobuild_hcr_family.sh {{args}} \
        2>&1 | tee test-logs/integration_hx_s10_each_platform_lane_executes_the_reprobuild_hcr_family.log

integration_hx_s10_a_zero_case_result_is_not_a_pass *args:
    mkdir -p test-logs
    bash tests/integration/test_hx_s10_a_zero_case_result_is_not_a_pass.sh {{args}} \
        2>&1 | tee test-logs/integration_hx_s10_a_zero_case_result_is_not_a_pass.log

# Linux HCR provider, design §6.2 "Deadlock hazards" / §11.2: no claim-map or
# libc mapping call while tier-2 quiescence holds other threads parked. Runs
# the production agent compiled whole into a C driver; no Nim needed.
# A shebang recipe so `pipefail` holds and `tee` cannot turn a red gate green;
# `.github/workflows/hcr-lanes.yml` runs it in the Linux lane.
integration_hcr_linux_claim_map_is_never_called_with_threads_parked:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p test-logs
    bash tests/integration/test_hcr_linux_claim_map_is_never_called_with_threads_parked.sh \
        2>&1 | tee test-logs/integration_hcr_linux_claim_map_is_never_called_with_threads_parked.log

e2e_scoop_adapter_realize_and_launch:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_scoop_adapter_realize_and_launch \
        --out:build/test-bin/e2e_scoop_adapter_realize_and_launch \
        tests/e2e/scoop/t_e2e_scoop_adapter_realize_and_launch.nim \
        2>&1 | tee test-logs/e2e_scoop_adapter_realize_and_launch.log

e2e_scoop_adapter_diagnostics:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_scoop_adapter_diagnostics \
        --out:build/test-bin/e2e_scoop_adapter_diagnostics \
        tests/e2e/scoop/t_e2e_scoop_adapter_diagnostics.nim \
        2>&1 | tee test-logs/e2e_scoop_adapter_diagnostics.log

e2e_scoop_practical_hardening:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_scoop_practical_hardening \
        --out:build/test-bin/e2e_scoop_practical_hardening \
        tests/e2e/scoop/t_e2e_scoop_practical_hardening.nim \
        2>&1 | tee test-logs/e2e_scoop_practical_hardening.log

integration_local_store_layout_and_atomic_writes:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_local_store_layout_and_atomic_writes \
        --out:build/test-bin/integration_local_store_layout_and_atomic_writes \
        tests/integration/t_integration_local_store_layout_and_atomic_writes.nim \
        2>&1 | tee test-logs/integration_local_store_layout_and_atomic_writes.log

integration_local_store_gc:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_local_store_gc \
        --out:build/test-bin/integration_local_store_gc \
        tests/integration/t_integration_local_store_gc.nim \
        2>&1 | tee test-logs/integration_local_store_gc.log

e2e_local_store_unified_across_adapters:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_local_store_unified_across_adapters \
        --out:build/test-bin/e2e_local_store_unified_across_adapters \
        tests/e2e/external-packages/t_e2e_local_store_unified_across_adapters.nim \
        2>&1 | tee test-logs/e2e_local_store_unified_across_adapters.log

integration_launch_plan_binding_strategies:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_launch_plan_binding_strategies \
        --out:build/test-bin/integration_launch_plan_binding_strategies \
        tests/integration/t_integration_launch_plan_binding_strategies.nim \
        2>&1 | tee test-logs/integration_launch_plan_binding_strategies.log

e2e_windows_launcher_isolation:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_windows_launcher_isolation \
        --out:build/test-bin/e2e_windows_launcher_isolation \
        tests/e2e/launcher-isolation/t_e2e_windows_launcher_isolation.nim \
        2>&1 | tee test-logs/e2e_windows_launcher_isolation.log

repro_launcher_binary:
    mkdir -p test-logs build/nimcache
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro-launcher \
        --out:build/repro-launcher.exe \
        apps/repro-launcher/repro_launcher.nim \
        2>&1 | tee test-logs/repro_launcher_binary.log

integration_provider_fragment_refresh_and_pruning:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_provider_fragment_refresh_and_pruning \
        --out:build/test-bin/integration_provider_fragment_refresh_and_pruning \
        tests/integration/t_integration_provider_fragment_refresh_and_pruning.nim \
        2>&1 | tee test-logs/integration_provider_fragment_refresh_and_pruning.log

integration_output_cleanup_executor:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_output_cleanup_executor \
        --out:build/test-bin/integration_output_cleanup_executor \
        tests/integration/t_output_cleanup_executor.nim \
        2>&1 | tee test-logs/integration_output_cleanup_executor.log

integration_provider_file_driven_fanout_cleanup:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_provider_file_driven_fanout_cleanup \
        --out:build/test-bin/integration_provider_file_driven_fanout_cleanup \
        tests/integration/t_provider_file_driven_fanout_cleanup.nim \
        2>&1 | tee test-logs/integration_provider_file_driven_fanout_cleanup.log

integration_configurable_system_basic_resolution:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_configurable_system_basic_resolution \
        --out:build/test-bin/integration_configurable_system_basic_resolution \
        tests/integration/t_integration_configurable_system_basic_resolution.nim \
        2>&1 | tee test-logs/integration_configurable_system_basic_resolution.log

integration_configurable_system_incremental_refinalize:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_configurable_system_incremental_refinalize \
        --out:build/test-bin/integration_configurable_system_incremental_refinalize \
        tests/integration/t_integration_configurable_system_incremental_refinalize.nim \
        2>&1 | tee test-logs/integration_configurable_system_incremental_refinalize.log

integration_configurable_persistent_lookup:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_configurable_persistent_lookup \
        --out:build/test-bin/integration_configurable_persistent_lookup \
        tests/integration/t_integration_configurable_persistent_lookup.nim \
        2>&1 | tee test-logs/integration_configurable_persistent_lookup.log

integration_configurable_staged_field_access:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_configurable_staged_field_access \
        --out:build/test-bin/integration_configurable_staged_field_access \
        tests/integration/t_integration_configurable_staged_field_access.nim \
        2>&1 | tee test-logs/integration_configurable_staged_field_access.log

integration_configurable_doc_comment_directives:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_configurable_doc_comment_directives \
        --out:build/test-bin/integration_configurable_doc_comment_directives \
        tests/integration/t_integration_configurable_doc_comment_directives.nim \
        2>&1 | tee test-logs/integration_configurable_doc_comment_directives.log

e2e_configurable_system_in_dsl:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_configurable_system_in_dsl \
        --out:build/test-bin/e2e_configurable_system_in_dsl \
        tests/e2e/configurable-system/t_e2e_configurable_system_in_dsl.nim \
        2>&1 | tee test-logs/e2e_configurable_system_in_dsl.log

e2e_generated_config_file_block_macro:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_generated_config_file_block_macro \
        --out:build/test-bin/e2e_generated_config_file_block_macro \
        tests/e2e/generated-config/t_e2e_generated_config_file_block_macro.nim \
        2>&1 | tee test-logs/e2e_generated_config_file_block_macro.log

e2e_generated_config_file_json_value:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_generated_config_file_json_value \
        --out:build/test-bin/e2e_generated_config_file_json_value \
        tests/e2e/generated-config/t_e2e_generated_config_file_json_value.nim \
        2>&1 | tee test-logs/e2e_generated_config_file_json_value.log

e2e_generated_config_file_external_template:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_generated_config_file_external_template \
        --out:build/test-bin/e2e_generated_config_file_external_template \
        tests/e2e/generated-config/t_e2e_generated_config_file_external_template.nim \
        2>&1 | tee test-logs/e2e_generated_config_file_external_template.log

e2e_generated_config_file_managed_block:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_generated_config_file_managed_block \
        --out:build/test-bin/e2e_generated_config_file_managed_block \
        tests/e2e/generated-config/t_e2e_generated_config_file_managed_block.nim \
        2>&1 | tee test-logs/e2e_generated_config_file_managed_block.log

e2e_managed_block_cache_key_isolation:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_managed_block_cache_key_isolation \
        --out:build/test-bin/e2e_managed_block_cache_key_isolation \
        tests/e2e/generated-config/t_e2e_managed_block_cache_key_isolation.nim \
        2>&1 | tee test-logs/e2e_managed_block_cache_key_isolation.log

smoke_repro_profile:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/smoke_repro_profile \
        --out:build/test-bin/smoke_repro_profile \
        libs/repro_profile/tests/t_smoke_repro_profile.nim \
        2>&1 | tee test-logs/smoke_repro_profile.log

smoke_repro_profile_intent:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/smoke_repro_profile_intent \
        --out:build/test-bin/smoke_repro_profile_intent \
        libs/repro_profile_intent/tests/t_smoke_repro_profile_intent.nim \
        2>&1 | tee test-logs/smoke_repro_profile_intent.log

e2e_repro_profile_compile:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/e2e_repro_profile_compile \
        --out:build/test-bin/e2e_repro_profile_compile \
        tests/e2e/m83/t_e2e_repro_profile_compile.nim \
        2>&1 | tee test-logs/e2e_repro_profile_compile.log

smoke_repro_profile_compile:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/smoke_repro_profile_compile \
        --out:build/test-bin/smoke_repro_profile_compile \
        libs/repro_profile_compile/tests/t_smoke_repro_profile_compile.nim \
        2>&1 | tee test-logs/smoke_repro_profile_compile.log

e2e_repro_profile_compile_via_action:
    mkdir -p test-logs build/test-bin build/nimcache build/bin
    bash ./scripts/build_apps.sh
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/e2e_repro_profile_compile_via_action \
        --out:build/test-bin/e2e_repro_profile_compile_via_action \
        tests/e2e/m83/t_e2e_repro_profile_compile_via_action.nim \
        2>&1 | tee test-logs/e2e_repro_profile_compile_via_action.log

smoke_module_imports:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/smoke_module_imports \
        --out:build/test-bin/smoke_module_imports \
        libs/repro_profile_compile/tests/t_smoke_module_imports.nim \
        2>&1 | tee test-logs/smoke_module_imports.log

e2e_profile_modules:
    mkdir -p test-logs build/test-bin build/nimcache build/bin
    bash ./scripts/build_apps.sh
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/e2e_profile_modules \
        --out:build/test-bin/e2e_profile_modules \
        tests/e2e/m83/t_e2e_profile_modules.nim \
        2>&1 | tee test-logs/e2e_profile_modules.log

e2e_compile_fail_is_hard_error:
    # M83 Phase F3 gate: profile compile failure is a HARD error
    # across `repro home apply`, `repro home apply --plan`, and
    # `repro home plan` (no legacy-parser auto-fallback).
    mkdir -p test-logs build/test-bin build/nimcache build/bin
    bash ./scripts/build_apps.sh
    nim c -r \
        --threads:on \
        --hints:off \
        --warnings:off \
        --nimcache:build/nimcache/e2e_compile_fail_is_hard_error \
        --out:build/test-bin/e2e_compile_fail_is_hard_error \
        tests/e2e/m83/t_e2e_compile_fail_is_hard_error.nim \
        2>&1 | tee test-logs/e2e_compile_fail_is_hard_error.log

integration_intent_layer_round_trip:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_intent_layer_round_trip \
        --out:build/test-bin/integration_intent_layer_round_trip \
        tests/e2e/home-intent/t_integration_intent_layer_round_trip.nim \
        2>&1 | tee test-logs/integration_intent_layer_round_trip.log

integration_intent_layer_config_section:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_intent_layer_config_section \
        --out:build/test-bin/integration_intent_layer_config_section \
        tests/e2e/home-intent/t_integration_intent_layer_config_section.nim \
        2>&1 | tee test-logs/integration_intent_layer_config_section.log

e2e_repro_home_intent_commands:
    mkdir -p test-logs build/bin build/test-bin build/nimcache
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_intent_commands.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_intent_commands.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_intent_commands.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_intent_commands \
        --out:build/test-bin/e2e_repro_home_intent_commands \
        tests/e2e/home-intent/t_e2e_repro_home_intent_commands.nim \
        2>&1 | tee test-logs/e2e_repro_home_intent_commands.log

integration_pointer_envelope_and_history_enumeration:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_pointer_envelope_and_history_enumeration.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_pointer_envelope_and_history_enumeration.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_pointer_envelope_and_history_enumeration.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_pointer_envelope_and_history_enumeration \
        --out:build/test-bin/integration_pointer_envelope_and_history_enumeration \
        tests/e2e/home-generations/t_integration_pointer_envelope_and_history_enumeration.nim \
        2>&1 | tee test-logs/integration_pointer_envelope_and_history_enumeration.log

integration_activation_manifest_dedup_in_cas:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_activation_manifest_dedup_in_cas \
        --out:build/test-bin/integration_activation_manifest_dedup_in_cas \
        tests/e2e/home-generations/t_integration_activation_manifest_dedup_in_cas.nim \
        2>&1 | tee test-logs/integration_activation_manifest_dedup_in_cas.log

integration_apply_lock_serializes:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c \
        --hints:off \
        --nimcache:build/nimcache/harness_apply_lock_holder \
        --out:build/test-bin/harness_apply_lock_holder \
        tests/e2e/home-generations/harness_apply_lock_holder.nim \
        2>&1 | tee test-logs/integration_apply_lock_serializes.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_apply_lock_serializes \
        --out:build/test-bin/integration_apply_lock_serializes \
        tests/e2e/home-generations/t_integration_apply_lock_serializes.nim \
        2>&1 | tee test-logs/integration_apply_lock_serializes.log

integration_remote_apply_activation_bundle_phase_a:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_remote_apply_activation_bundle_phase_a.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_activation_bundle_phase_a.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_activation_bundle_phase_a.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_remote_apply_activation_bundle_phase_a \
        --out:build/test-bin/integration_remote_apply_activation_bundle_phase_a \
        tests/e2e/m71/t_integration_remote_apply_activation_bundle_phase_a.nim \
        2>&1 | tee test-logs/integration_remote_apply_activation_bundle_phase_a.log

integration_remote_apply_cross_host_evaluation_phase_b:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_remote_apply_cross_host_evaluation_phase_b.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_cross_host_evaluation_phase_b.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_cross_host_evaluation_phase_b.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_remote_apply_cross_host_evaluation_phase_b \
        --out:build/test-bin/integration_remote_apply_cross_host_evaluation_phase_b \
        tests/e2e/m71/t_integration_remote_apply_cross_host_evaluation_phase_b.nim \
        2>&1 | tee test-logs/integration_remote_apply_cross_host_evaluation_phase_b.log

integration_remote_apply_ssh_transfer_phase_c:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_remote_apply_ssh_transfer_phase_c.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_ssh_transfer_phase_c.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_ssh_transfer_phase_c.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_remote_apply_ssh_transfer_phase_c \
        --out:build/test-bin/integration_remote_apply_ssh_transfer_phase_c \
        tests/e2e/m71/t_integration_remote_apply_ssh_transfer_phase_c.nim \
        2>&1 | tee test-logs/integration_remote_apply_ssh_transfer_phase_c.log

integration_remote_apply_remote_activation_phase_d:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_remote_apply_remote_activation_phase_d.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_remote_activation_phase_d.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_remote_apply_remote_activation_phase_d.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_remote_apply_remote_activation_phase_d \
        --out:build/test-bin/integration_remote_apply_remote_activation_phase_d \
        tests/e2e/m71/t_integration_remote_apply_remote_activation_phase_d.nim \
        2>&1 | tee test-logs/integration_remote_apply_remote_activation_phase_d.log

e2e_remote_apply_home_profile_phase_e:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_remote_apply_home_profile_phase_e.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_remote_apply_home_profile_phase_e.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_remote_apply_home_profile_phase_e.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_remote_apply_home_profile_phase_e \
        --out:build/test-bin/e2e_remote_apply_home_profile_phase_e \
        tests/e2e/m71/t_e2e_remote_apply_home_profile_phase_e.nim \
        2>&1 | tee test-logs/e2e_remote_apply_home_profile_phase_e.log

e2e_repro_home_apply_fresh_install:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_fresh_install.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_fresh_install.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_fresh_install.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_apply_fresh_install \
        --out:build/test-bin/e2e_repro_home_apply_fresh_install \
        tests/e2e/home-apply/t_e2e_repro_home_apply_fresh_install.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_fresh_install.log

e2e_repro_home_apply_noop:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_noop.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_noop.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_noop.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_apply_noop \
        --out:build/test-bin/e2e_repro_home_apply_noop \
        tests/e2e/home-apply/t_e2e_repro_home_apply_noop.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_noop.log

e2e_repro_home_apply_partial_recovery:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_partial_recovery.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_partial_recovery.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_apply_partial_recovery.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_apply_partial_recovery \
        --out:build/test-bin/e2e_repro_home_apply_partial_recovery \
        tests/e2e/home-apply/t_e2e_repro_home_apply_partial_recovery.nim \
        2>&1 | tee test-logs/e2e_repro_home_apply_partial_recovery.log

e2e_repro_home_add_remove_immediate:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_add_remove_immediate.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_add_remove_immediate.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_add_remove_immediate.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_add_remove_immediate \
        --out:build/test-bin/e2e_repro_home_add_remove_immediate \
        tests/e2e/home-apply/t_e2e_repro_home_add_remove_immediate.nim \
        2>&1 | tee test-logs/e2e_repro_home_add_remove_immediate.log

e2e_stow_auto_discovery_and_materialization:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_stow_auto_discovery_and_materialization.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_stow_auto_discovery_and_materialization.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_stow_auto_discovery_and_materialization.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_stow_auto_discovery_and_materialization \
        --out:build/test-bin/e2e_stow_auto_discovery_and_materialization \
        tests/e2e/home-apply/t_e2e_stow_auto_discovery_and_materialization.nim \
        2>&1 | tee test-logs/e2e_stow_auto_discovery_and_materialization.log

e2e_stow_suppression_and_warnings:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_stow_suppression_and_warnings.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_stow_suppression_and_warnings.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_stow_suppression_and_warnings.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_stow_suppression_and_warnings \
        --out:build/test-bin/e2e_stow_suppression_and_warnings \
        tests/e2e/home-apply/t_e2e_stow_suppression_and_warnings.nim \
        2>&1 | tee test-logs/e2e_stow_suppression_and_warnings.log

e2e_repro_home_rollback_round_trip:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_rollback_round_trip.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_rollback_round_trip.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_rollback_round_trip.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_rollback_round_trip \
        --out:build/test-bin/e2e_repro_home_rollback_round_trip \
        tests/e2e/home-rollback/t_e2e_repro_home_rollback_round_trip.nim \
        2>&1 | tee test-logs/e2e_repro_home_rollback_round_trip.log

e2e_repro_home_rollback_user_edit_protection:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_rollback_user_edit_protection.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_rollback_user_edit_protection.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_rollback_user_edit_protection.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_rollback_user_edit_protection \
        --out:build/test-bin/e2e_repro_home_rollback_user_edit_protection \
        tests/e2e/home-rollback/t_e2e_repro_home_rollback_user_edit_protection.nim \
        2>&1 | tee test-logs/e2e_repro_home_rollback_user_edit_protection.log

e2e_repro_home_set_triggers_focused_rebuild:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_home_set_triggers_focused_rebuild.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_set_triggers_focused_rebuild.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_home_set_triggers_focused_rebuild.build.log
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_repro_home_set_triggers_focused_rebuild \
        --out:build/test-bin/e2e_repro_home_set_triggers_focused_rebuild \
        tests/e2e/home-set-get/t_e2e_repro_home_set_triggers_focused_rebuild.nim \
        2>&1 | tee test-logs/e2e_repro_home_set_triggers_focused_rebuild.log

e2e_home_resource_lifecycle_create_update_destroy:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_home_resource_lifecycle_create_update_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_home_resource_lifecycle_create_update_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_home_resource_lifecycle_create_update_destroy.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_home_resource_lifecycle_create_update_destroy \
        --out:build/test-bin/e2e_home_resource_lifecycle_create_update_destroy \
        tests/e2e/home-resources/t_e2e_home_resource_lifecycle.nim \
        2>&1 | tee test-logs/e2e_home_resource_lifecycle_create_update_destroy.log

e2e_home_registry_typed_value_kinds:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_home_registry_typed_value_kinds.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_home_registry_typed_value_kinds.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_home_registry_typed_value_kinds.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_home_registry_typed_value_kinds \
        --out:build/test-bin/e2e_home_registry_typed_value_kinds \
        tests/e2e/home-resources/t_e2e_home_registry_typed_value_kinds.nim \
        2>&1 | tee test-logs/e2e_home_registry_typed_value_kinds.log

e2e_home_resource_rollback_preserves_unrelated:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_home_resource_rollback_preserves_unrelated.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_home_resource_rollback_preserves_unrelated.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_home_resource_rollback_preserves_unrelated.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_home_resource_rollback_preserves_unrelated \
        --out:build/test-bin/e2e_home_resource_rollback_preserves_unrelated \
        tests/e2e/home-resources/t_e2e_home_resource_rollback_preserves_unrelated.nim \
        2>&1 | tee test-logs/e2e_home_resource_rollback_preserves_unrelated.log

e2e_macos_user_default_restart_target:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_macos_user_default_restart_target.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_macos_user_default_restart_target.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_macos_user_default_restart_target.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_macos_user_default_restart_target \
        --out:build/test-bin/e2e_macos_user_default_restart_target \
        tests/e2e/home-resources/t_e2e_macos_user_default_restart_target.nim \
        2>&1 | tee test-logs/e2e_macos_user_default_restart_target.log

integration_resource_move:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_resource_move.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_resource_move.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_resource_move.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_resource_move \
        --out:build/test-bin/integration_resource_move \
        tests/e2e/home-resources/t_integration_resource_move.nim \
        2>&1 | tee test-logs/integration_resource_move.log

integration_prevent_destroy:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_prevent_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_prevent_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_prevent_destroy.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_prevent_destroy \
        --out:build/test-bin/integration_prevent_destroy \
        tests/e2e/home-resources/t_integration_prevent_destroy.nim \
        2>&1 | tee test-logs/integration_prevent_destroy.log

e2e_dotfiles_replacement_on_real_host:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_dotfiles_replacement_on_real_host.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_dotfiles_replacement_on_real_host.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_dotfiles_replacement_on_real_host.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_dotfiles_replacement_on_real_host \
        --out:build/test-bin/e2e_dotfiles_replacement_on_real_host \
        tests/e2e/dotfiles-replacement/t_e2e_dotfiles_replacement_on_real_host.nim \
        2>&1 | tee test-logs/e2e_dotfiles_replacement_on_real_host.log

integration_production_package_catalog:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_production_package_catalog.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_production_package_catalog.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_production_package_catalog.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_production_package_catalog \
        --out:build/test-bin/integration_production_package_catalog \
        tests/e2e/m72/t_integration_production_package_catalog.nim \
        2>&1 | tee test-logs/integration_production_package_catalog.log

e2e_apply_plan_dry_run:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_apply_plan_dry_run.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_apply_plan_dry_run.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_apply_plan_dry_run.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_apply_plan_dry_run \
        --out:build/test-bin/e2e_apply_plan_dry_run \
        tests/e2e/m72/t_e2e_apply_plan_dry_run.nim \
        2>&1 | tee test-logs/e2e_apply_plan_dry_run.log

integration_stow_non_destructive_over_existing:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_stow_non_destructive_over_existing.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_stow_non_destructive_over_existing.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_stow_non_destructive_over_existing.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_stow_non_destructive_over_existing \
        --out:build/test-bin/integration_stow_non_destructive_over_existing \
        tests/e2e/m72/t_integration_stow_non_destructive_over_existing.nim \
        2>&1 | tee test-logs/integration_stow_non_destructive_over_existing.log

integration_stow_gnu_package_layout:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_stow_gnu_package_layout.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_stow_gnu_package_layout.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_stow_gnu_package_layout.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_stow_gnu_package_layout \
        --out:build/test-bin/integration_stow_gnu_package_layout \
        tests/e2e/m73/t_integration_stow_gnu_package_layout.nim \
        2>&1 | tee test-logs/integration_stow_gnu_package_layout.log

integration_scoop_manifest_bin_resolution:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_scoop_manifest_bin_resolution \
        --out:build/test-bin/integration_scoop_manifest_bin_resolution \
        tests/e2e/m74/t_integration_scoop_manifest_bin_resolution.nim \
        2>&1 | tee test-logs/integration_scoop_manifest_bin_resolution.log

integration_scoop_probe_gui_and_timeout:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_scoop_probe_gui_and_timeout \
        --out:build/test-bin/integration_scoop_probe_gui_and_timeout \
        tests/e2e/m75/t_integration_scoop_probe_gui_and_timeout.nim \
        2>&1 | tee test-logs/integration_scoop_probe_gui_and_timeout.log

integration_stow_byte_identical_target_is_cache_hit:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_stow_byte_identical_target_is_cache_hit.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_stow_byte_identical_target_is_cache_hit.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_stow_byte_identical_target_is_cache_hit.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_stow_byte_identical_target_is_cache_hit \
        --out:build/test-bin/integration_stow_byte_identical_target_is_cache_hit \
        tests/e2e/m76/t_integration_stow_byte_identical_target_is_cache_hit.nim \
        2>&1 | tee test-logs/integration_stow_byte_identical_target_is_cache_hit.log

integration_scoop_installed_version_survives_bucket_drift:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    # NOTE: the `--out` binary is deliberately named `m77_scoop_bucket_drift`
    # rather than after the gate. Windows' installer-detection heuristic
    # auto-elevates any executable whose filename contains the substring
    # "install" (the gate name has "installed"), and an elevation prompt
    # fails closed in a non-interactive CI shell with "The requested
    # operation requires elevation." The gate / recipe / log names stay
    # the spec name; only the on-disk binary leaf is detoxed.
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/m77_scoop_bucket_drift \
        --out:build/test-bin/m77_scoop_bucket_drift \
        tests/e2e/m77/t_integration_scoop_installed_version_survives_bucket_drift.nim \
        2>&1 | tee test-logs/integration_scoop_installed_version_survives_bucket_drift.log

e2e_profile_declared_resources_apply:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_profile_declared_resources_apply.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_profile_declared_resources_apply.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_profile_declared_resources_apply.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_profile_declared_resources_apply \
        --out:build/test-bin/e2e_profile_declared_resources_apply \
        tests/e2e/m78/t_e2e_profile_declared_resources_apply.nim \
        2>&1 | tee test-logs/e2e_profile_declared_resources_apply.log

integration_shell_integration_replan_idempotent:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_shell_integration_replan_idempotent.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_shell_integration_replan_idempotent.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_shell_integration_replan_idempotent.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_shell_integration_replan_idempotent \
        --out:build/test-bin/integration_shell_integration_replan_idempotent \
        tests/e2e/m79/t_integration_shell_integration_replan_idempotent.nim \
        2>&1 | tee test-logs/integration_shell_integration_replan_idempotent.log

integration_plan_classifier_bucket_drift_is_cache_hit:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_plan_classifier_bucket_drift_is_cache_hit.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_plan_classifier_bucket_drift_is_cache_hit.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_plan_classifier_bucket_drift_is_cache_hit.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_plan_classifier_bucket_drift_is_cache_hit \
        --out:build/test-bin/integration_plan_classifier_bucket_drift_is_cache_hit \
        tests/e2e/m80/t_integration_plan_classifier_bucket_drift_is_cache_hit.nim \
        2>&1 | tee test-logs/integration_plan_classifier_bucket_drift_is_cache_hit.log

integration_privileged_broker_single_prompt:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/integration_privileged_broker_single_prompt.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/integration_privileged_broker_single_prompt.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/integration_privileged_broker_single_prompt.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/integration_privileged_broker_single_prompt \
        --out:build/test-bin/integration_privileged_broker_single_prompt \
        tests/e2e/m81/t_integration_privileged_broker_single_prompt.nim \
        2>&1 | tee test-logs/integration_privileged_broker_single_prompt.log

e2e_windows_registry_system_scope:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_windows_registry_system_scope.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_windows_registry_system_scope.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_windows_registry_system_scope.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_windows_registry_system_scope \
        --out:build/test-bin/e2e_windows_registry_system_scope \
        tests/e2e/m69/t_e2e_windows_registry_system_scope.nim \
        2>&1 | tee test-logs/e2e_windows_registry_system_scope.log

e2e_repro_infra_plan_apply_convergent:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_infra_plan_apply_convergent.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_infra_plan_apply_convergent.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_infra_plan_apply_convergent.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_infra_plan_apply_convergent \
        --out:build/test-bin/e2e_repro_infra_plan_apply_convergent \
        tests/e2e/m69/t_e2e_repro_infra_plan_apply_convergent.nim \
        2>&1 | tee test-logs/e2e_repro_infra_plan_apply_convergent.log

e2e_windows_optional_feature_and_capability:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_windows_optional_feature_and_capability.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_windows_optional_feature_and_capability.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_windows_optional_feature_and_capability.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_windows_optional_feature_and_capability \
        --out:build/test-bin/e2e_windows_optional_feature_and_capability \
        tests/e2e/m69/t_e2e_windows_optional_feature_and_capability.nim \
        2>&1 | tee test-logs/e2e_windows_optional_feature_and_capability.log

e2e_repro_system_command_family:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_system_command_family.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_system_command_family.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_system_command_family.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_system_command_family \
        --out:build/test-bin/e2e_repro_system_command_family \
        tests/e2e/m69/t_e2e_repro_system_command_family.nim \
        2>&1 | tee test-logs/e2e_repro_system_command_family.log

e2e_windows_vs_installer:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_windows_vs_installer.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_windows_vs_installer.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_windows_vs_installer.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_windows_vs_installer \
        --out:build/test-bin/e2e_windows_vs_installer \
        tests/e2e/m69/t_e2e_windows_vs_installer.nim \
        2>&1 | tee test-logs/e2e_windows_vs_installer.log

e2e_repro_infra_passwd_user_safe_destroy:
    mkdir -p test-logs build/bin build/test-bin build/nimcache build/test-tmp
    # BOTH CLI images (see the note on `bootstrap` above): `repro` is the
    # thin daemon client a test drives and `reprobuild` is the engine it
    # hands over to. Building only one leaves the other at whatever the
    # last recipe or `build_apps.sh` run left behind. The engine's graph
    # helper image is built beside them for the same reason.
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild \
        --out:build/bin/reprobuild \
        apps/repro/repro.nim \
        2>&1 | tee test-logs/e2e_repro_infra_passwd_user_safe_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/repro \
        --out:build/bin/repro \
        apps/repro-client/repro_client.nim \
        2>&1 | tee -a test-logs/e2e_repro_infra_passwd_user_safe_destroy.build.log
    nim c \
        --hints:off \
        --nimcache:build/nimcache/reprobuild-helper \
        --out:build/bin/reprobuild-helper \
        apps/reprobuild-helper/reprobuild_helper.nim \
        2>&1 | tee -a test-logs/e2e_repro_infra_passwd_user_safe_destroy.build.log
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_infra_passwd_user_safe_destroy \
        --out:build/test-bin/e2e_repro_infra_passwd_user_safe_destroy \
        tests/e2e/m69/t_e2e_repro_infra_passwd_user_safe_destroy.nim \
        2>&1 | tee test-logs/e2e_repro_infra_passwd_user_safe_destroy.log

# M82 Phase B verification gate — pure logic, runs on every host. No
# Hyper-V VM / no broker / no real Windows API needed: the gate
# exercises the planner's dependency-graph + topological-sort path
# against fixture profile text. The companion REAL Hyper-V scenario
# (`integration_intra_batch_capability_to_service`) is exercised
# separately via `tools/hyperv-m69-system/`.
e2e_repro_infra_depends_on_topological:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_infra_depends_on_topological \
        --out:build/test-bin/e2e_repro_infra_depends_on_topological \
        tests/e2e/m69/t_e2e_repro_infra_depends_on_topological.nim \
        2>&1 | tee test-logs/e2e_repro_infra_depends_on_topological.log

# M82 home-scope follow-up verification gate — pure logic, runs on
# every host. The home-scope analog of
# `e2e_repro_infra_depends_on_topological`: exercises the home
# planner's `dep_graph` module + the `composeDesiredResources`
# topological-sort path against fixture `home.nim` text. Asserts the
# action stream is cycle-refusing, dependency-correct, and
# declaration-stable across runs.
e2e_repro_home_depends_on_topological:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_home_depends_on_topological \
        --out:build/test-bin/e2e_repro_home_depends_on_topological \
        tests/e2e/m68/t_e2e_repro_home_depends_on_topological.nim \
        2>&1 | tee test-logs/e2e_repro_home_depends_on_topological.log

# M68 home-scope follow-up verification gate — pure logic, runs on
# every host. End-to-end exercise of the `fs.userFile` driver — the
# home-scope analogue of system-scope `fs.systemFile` (M69 Phase C).
# Verifies fresh write, cache-hit no-op on re-apply, drift overwrite,
# atomic-write recovery, POSIX mode application (POSIX-only), and the
# `${HOME}` prefix expansion. Cross-platform; mode assertions guarded
# by `when not defined(windows)`.
e2e_repro_home_fs_user_file:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_home_fs_user_file \
        --out:build/test-bin/e2e_repro_home_fs_user_file \
        tests/e2e/m68/t_e2e_repro_home_fs_user_file.nim \
        2>&1 | tee test-logs/e2e_repro_home_fs_user_file.log

# M82 Phase C verification gate — pure logic, runs on every host. The
# DRIFT HALF of `integration_intra_batch_capability_to_service`: the
# planner's plan-time external-drift detection seen end-to-end across
# a synthesized cycle (apply -> out-of-band mutator -> re-plan). The
# capability/service intra-batch half lives in `tools/hyperv-m69-system/`
# and is run by the reviewer; this gate covers the drift-surface
# regressions on every CI run without a VM.
e2e_repro_infra_plan_time_external_drift:
    mkdir -p test-logs build/test-bin build/nimcache build/test-tmp
    nim c -r \
        --threads:on \
        --warning:UnusedImport:off \
        --warning:CaseTransition:off \
        --nimcache:build/nimcache/e2e_repro_infra_plan_time_external_drift \
        --out:build/test-bin/e2e_repro_infra_plan_time_external_drift \
        tests/e2e/m69/t_e2e_repro_infra_plan_time_external_drift.nim \
        2>&1 | tee test-logs/e2e_repro_infra_plan_time_external_drift.log

repomix *args:
    mkdir -p {{REPOMIX_OUT_DIR}}
    repomix \
        . \
        --output {{REPOMIX_OUT_DIR}}/Reprobuild.md \
        --style markdown \
        --header-text "Reprobuild public repository" \
        --ignore "repomix/**,bench-results/**,build/**,references/**" \
        {{args}}

check-repo-requirements:
    bash ./scripts/check_repo_requirements.sh

# Stage share/repro as a release archive does and prove it alone closes an
# installed reprobuild's compiles. The release job's gate, with no build; run
# it before tagging. Also part of `just lint`.
release-source-closure:
    bash ./scripts/release/check_staged_release_sources.sh

# Verify the Nim toolchain can complete a compile while the io-monitor shim is
# interposed. Requires a built shim (`just test` bootstraps one); this is the
# same probe `scripts/run_tests.sh` runs before the suite.
check-toolchain-dlopen lib_dir="build/lib":
    bash ./scripts/check_toolchain_dlopen.sh {{lib_dir}}

e2e_hcr_linux_concurrent_patch_no_torn_instruction:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_concurrent_patch_no_torn_instruction \
        --out:build/test-bin/e2e_hcr_linux_concurrent_patch_no_torn_instruction \
        tests/e2e/hcr-linux-threads/t_e2e_hcr_linux_concurrent_patch_no_torn_instruction.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_concurrent_patch_no_torn_instruction.log

integration_hcr_linux_concurrent_patch_gate_conditions:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_concurrent_patch_gate_conditions \
        --out:build/test-bin/integration_hcr_linux_concurrent_patch_gate_conditions \
        tests/e2e/hcr-linux-threads/t_integration_hcr_linux_concurrent_patch_gate_conditions.nim \
        2>&1 | tee test-logs/integration_hcr_linux_concurrent_patch_gate_conditions.log

e2e_hcr_linux_quiescence_handshake_and_release:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_quiescence_handshake_and_release \
        --out:build/test-bin/e2e_hcr_linux_quiescence_handshake_and_release \
        tests/e2e/hcr-linux-threads/t_e2e_hcr_linux_quiescence_handshake_and_release.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_quiescence_handshake_and_release.log

integration_hcr_linux_quiescence_timeout_aborts_without_writing:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_quiescence_timeout_aborts_without_writing \
        --out:build/test-bin/integration_hcr_linux_quiescence_timeout_aborts_without_writing \
        tests/e2e/hcr-linux-threads/t_integration_hcr_linux_quiescence_timeout_aborts_without_writing.nim \
        2>&1 | tee test-logs/integration_hcr_linux_quiescence_timeout_aborts_without_writing.log

integration_hcr_linux_signal_blocked_thread_refused_by_name:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_signal_blocked_thread_refused_by_name \
        --out:build/test-bin/integration_hcr_linux_signal_blocked_thread_refused_by_name \
        tests/e2e/hcr-linux-threads/t_integration_hcr_linux_signal_blocked_thread_refused_by_name.nim \
        2>&1 | tee test-logs/integration_hcr_linux_signal_blocked_thread_refused_by_name.log

integration_hcr_linux_on_stack_function_reported_skipped:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_on_stack_function_reported_skipped \
        --out:build/test-bin/integration_hcr_linux_on_stack_function_reported_skipped \
        tests/e2e/hcr-linux-threads/t_integration_hcr_linux_on_stack_function_reported_skipped.nim \
        2>&1 | tee test-logs/integration_hcr_linux_on_stack_function_reported_skipped.log

# HLX-M8 residue — §3.4's THREADED synchronized mode. Every other HLX-M8 target
# services the agent from `main` with the polling entry point; this one starts
# the agent on its own detached thread, keeps four worker threads calling the
# patched function throughout, and applies the reload from the application's
# loop. Two arms one argv flag apart: synchronized (the coordinator is blocked
# for the whole park) and automatic (it is not, and the callbacks run on the
# agent's thread).
integration_hcr_linux_threaded_synchronized_reload:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_threaded_synchronized_reload \
        --out:build/test-bin/integration_hcr_linux_threaded_synchronized_reload \
        tests/e2e/hcr-linux-rbhcr/t_integration_hcr_linux_threaded_synchronized_reload.nim \
        2>&1 | tee test-logs/integration_hcr_linux_threaded_synchronized_reload.log

# HLX-M5 residue — the registrations this milestone landed, driven through the
# path production uses. `repro watch --hcr` sends the rebuilt object and its
# `.eh_frame` as non-empty payloads over a real socket, and the target reports
# whether `_Unwind_Find_FDE` can then answer for the patched body and whether a
# debugger would find a symfile for it. Two further arms, one variable apart,
# separate "the payloads did the registration" from "patching registers things".
e2e_hcr_linux_registration_payloads_travel_over_the_production_wire:
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/e2e_hcr_linux_registration_payloads_travel_over_the_production_wire \
        --out:build/test-bin/e2e_hcr_linux_registration_payloads_travel_over_the_production_wire \
        tests/e2e/hcr-linux-unwind/t_e2e_hcr_linux_registration_payloads_travel_over_the_production_wire.nim \
        2>&1 | tee test-logs/e2e_hcr_linux_registration_payloads_travel_over_the_production_wire.log

# The Nim floor lane: the async suites that once awaited inside a `finally`,
# built and run with the lowest Nim this repository supports, 2.2.10 (owner
# decision 2026-11-07, moved from 2.2.4 by the operator decision of
# 2026-11-24). Needs the dev shell.
test-nim-floor *tests:
    bash scripts/run_nim_floor_lane.sh {{tests}}

# Exercise the actual fork parser and independent script publication guard.
test-format:
    bash ./tests/integration/t_format_preserves_meaning.sh

# Materialize the graph-owned C helper before the lane executes its Nim gate.
integration_hcr_linux_stack_mapping_changes_do_not_fault:
    ./build/bin/repro build --tool-provisioning=path --daemon=off --no-runquota .#hcr-linux-stack-access-fixture
    mkdir -p test-logs build/test-bin build/nimcache
    nim c -r \
        --threads:on \
        --nimcache:build/nimcache/integration_hcr_linux_stack_mapping_changes_do_not_fault \
        --out:build/test-bin/integration_hcr_linux_stack_mapping_changes_do_not_fault \
        tests/e2e/hcr-linux-threads/t_integration_hcr_linux_stack_mapping_changes_do_not_fault.nim \
        2>&1 | tee test-logs/integration_hcr_linux_stack_mapping_changes_do_not_fault.log

# User documentation site (docs/users/): standard Metacraft docs recipes.
build-docs:
    bash ./scripts/build_user_docs.sh build

dev-docs port="8000" host="127.0.0.1":
    cd docs/users && nim c -r --skipParentCfg --hints:off -o:build/dev src/dev.nim {{port}} {{host}}

serve-docs port="8000" host="127.0.0.1":
    cd docs/users && nim c -r --skipParentCfg --hints:off -o:build/serve_public src/serve_public.nim {{port}} {{host}}

open-docs port="8000":
    python3 -m webbrowser "http://127.0.0.1:{{port}}/"
