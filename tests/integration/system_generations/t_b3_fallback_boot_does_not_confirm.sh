#!/usr/bin/env bash
# t_b3_fallback_boot_does_not_confirm.sh — a boot of another generation
# must not confirm the staged one.
#
# When a staged generation fails before userspace (kernel panic, broken
# initrd, root mount failure), GRUB's `fallback` boots the `boot-prev`
# entry: the previously confirmed generation. That boot reaches
# multi-user.target with `<state>/staged-next` still present, so
# `reproos-confirm-generation.service` runs `reproos-rebuild confirm`.
# A generation becomes current only after it has itself booted, so that
# confirm must:
#
#   1. leave `<state>/current` on the generation that is running;
#   2. record the staged attempt as failed and clear `staged-next`;
#   3. point the GRUB default back at the confirmed generation, so the
#      next boot does not retry the failed one.
#
# Control: a boot of the staged generation itself still promotes it.
#
# The boot is simulated: the kernel command line each boot would get is
# taken from the `linux` line of the GRUB menu entry that boot uses, and
# handed to `confirm` through REPROOS_KERNEL_CMDLINE_FILE (which stands in
# for /proc/cmdline). A real boot through GRUB's `fallback` is not run.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_b3_common.sh"

make_workspace b3-fallback-boot
trap 'rm -rf "$WORK"' EXIT

CFG_B="$WORK/cfgB.nim"; write_config_service_only "$CFG_B"
GRUB_CFG="$BOOT/grub/grub.cfg"

echo "=== apply A -> generation 1, boot it, confirm ==="
apply_config "$CONFIG_A" 1700000000 >/dev/null
confirm_state
"$BIN" list --state-dir "$STATE" | grep -qE '^[[:space:]]*\*[[:space:]]+generation 1' \
  || { echo "FAIL: generation 1 not current after its own boot"; exit 1; }

echo "=== apply B -> generation 2 staged for the next boot ==="
apply_config "$CFG_B" 1700001000 >/dev/null
STAGED="$(tr -d '[:space:]' < "$STATE/staged-next")"
[[ "$STAGED" == "2" ]] || { echo "FAIL: staged-next='$STAGED', expected 2"; exit 1; }
grep -q 'set default="reproos-gen-2"' "$GRUB_CFG" \
  || { echo "FAIL: GRUB default is not generation 2 after apply"; cat "$GRUB_CFG"; exit 1; }
grep -q 'set fallback="reproos-boot-prev"' "$GRUB_CFG" \
  || { echo "FAIL: GRUB fallback is not boot-prev"; cat "$GRUB_CFG"; exit 1; }

echo "=== generation 2 fails before userspace; GRUB falls back to boot-prev ==="
FALLBACK_CMDLINE="$WORK/cmdline-boot-prev"
grub_entry_cmdline reproos-boot-prev > "$FALLBACK_CMDLINE"
echo "fallback boot cmdline: $(cat "$FALLBACK_CMDLINE")"

echo "=== the fallback boot reaches multi-user.target; the unit runs confirm ==="
set +e
CONFIRM_OUT="$(REPROOS_KERNEL_CMDLINE_FILE="$FALLBACK_CMDLINE" \
  "$BIN" confirm --state-dir "$STATE" --boot-dir "$BOOT" 2>&1)"
CONFIRM_RC=$?
set -e
echo "$CONFIRM_OUT"
echo "confirm exit=$CONFIRM_RC"

LIST_OUT="$("$BIN" list --state-dir "$STATE")"
echo "$LIST_OUT"
echo "$LIST_OUT" | grep -qE '^[[:space:]]*\*[[:space:]]+generation 1' \
  || { echo "FAIL: the fallback boot of generation 1 confirmed generation 2"; exit 1; }
[[ "$CONFIRM_RC" -eq 0 ]] \
  || { echo "FAIL: confirm on the fallback boot exited $CONFIRM_RC"; exit 1; }
[[ ! -f "$STATE/staged-next" ]] \
  || { echo "FAIL: the failed staged attempt was left in staged-next"; exit 1; }
[[ -f "$STATE/generations/2/boot-failed" ]] \
  || { echo "FAIL: the failed attempt of generation 2 was not recorded"; exit 1; }
echo "$CONFIRM_OUT" | grep -q 'generation 2 did not boot' \
  || { echo "FAIL: confirm did not report the failed attempt"; exit 1; }
grep -q 'set default="reproos-gen-1"' "$GRUB_CFG" \
  || { echo "FAIL: GRUB default still retries generation 2"; cat "$GRUB_CFG"; exit 1; }

echo "=== a second confirm on the same boot is a no-op ==="
REPROOS_KERNEL_CMDLINE_FILE="$FALLBACK_CMDLINE" \
  "$BIN" confirm --state-dir "$STATE" --boot-dir "$BOOT" >/dev/null
"$BIN" list --state-dir "$STATE" | grep -qE '^[[:space:]]*\*[[:space:]]+generation 1' \
  || { echo "FAIL: a repeated confirm moved current off generation 1"; exit 1; }

echo "=== a boot that names no generation cannot confirm one ==="
"$BIN" switch 2 --state-dir "$STATE" --boot-dir "$BOOT" --runtime-dir "$RUN" \
  --force-reboot --skip-unit-restart >/dev/null
[[ "$(tr -d '[:space:]' < "$STATE/staged-next")" == "2" ]] \
  || { echo "FAIL: switch --force-reboot did not stage generation 2"; exit 1; }
ANON_CMDLINE="$WORK/cmdline-anonymous"
echo "console=ttyS0,115200n8 init=/sbin/init rw" > "$ANON_CMDLINE"
set +e
REPROOS_KERNEL_CMDLINE_FILE="$ANON_CMDLINE" \
  "$BIN" confirm --state-dir "$STATE" --boot-dir "$BOOT" >/dev/null 2>&1
ANON_RC=$?
set -e
[[ "$ANON_RC" -ne 0 ]] \
  || { echo "FAIL: confirm succeeded without knowing the running generation"; exit 1; }
"$BIN" list --state-dir "$STATE" | grep -qE '^[[:space:]]*\*[[:space:]]+generation 1' \
  || { echo "FAIL: a boot of an unknown generation confirmed generation 2"; exit 1; }
[[ "$(tr -d '[:space:]' < "$STATE/staged-next")" == "2" ]] \
  || { echo "FAIL: an unidentified boot cleared the staged attempt"; exit 1; }

echo "=== control: a boot of generation 2 itself promotes it ==="
grep -q 'set default="reproos-gen-2"' "$GRUB_CFG" \
  || { echo "FAIL: GRUB default is not generation 2 after the re-stage"; cat "$GRUB_CFG"; exit 1; }
confirm_state
"$BIN" list --state-dir "$STATE" | grep -qE '^[[:space:]]*\*[[:space:]]+generation 2' \
  || { echo "FAIL: the boot of generation 2 did not confirm it"; exit 1; }
[[ ! -f "$STATE/staged-next" ]] || { echo "FAIL: staged-next left after the promotion"; exit 1; }
[[ ! -f "$STATE/generations/2/boot-failed" ]] \
  || { echo "FAIL: a generation that booted still carries its failure record"; exit 1; }

echo "PASS: t_b3_fallback_boot_does_not_confirm.sh"
