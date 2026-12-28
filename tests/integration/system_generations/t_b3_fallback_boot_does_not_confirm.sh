#!/usr/bin/env bash
# t_b3_fallback_boot_does_not_confirm.sh — B3 gate.
#
# A generation is confirmed only by a boot of that generation. When the
# staged one fails before userspace, GRUB boots the `boot-prev` entry,
# and that boot reaches multi-user.target with the staged-next flag still
# set. The confirm unit then runs in the OLD generation. It must not
# promote the generation that failed.
#
# A boot is simulated by handing `confirm` the kernel arguments of the
# grub.cfg entry that booted, and a new boot id. The booting itself
# (GRUB's own fallback) is not exercised here.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_b3_common.sh"

make_workspace b3-fallback-boot
trap 'rm -rf "$WORK"' EXIT

CFG_B="$WORK/cfgB.nim"; write_config_service_only "$CFG_B"

echo "=== a confirm before any reboot confirms nothing ==="
apply_config "$CONFIG_A" 1700000000
"$BIN" confirm --state-dir "$STATE" || true   # not 0 on a host without a boot id
expect_current "" "confirm before any reboot"
[[ -f "$STATE/staged-next" ]] || { echo "FAIL: generation 1 is no longer staged before its first boot"; exit 1; }

echo "=== control: a boot of the staged generation confirms it ==="
confirm_state
expect_current 1 "ordinary boot of generation 1"

echo "=== generation 2 fails to boot; GRUB falls back to generation 1 ==="
apply_config "$CFG_B" 1700001000
boot_entry reproos-boot-prev
rc=0; confirm_boot > "$WORK/confirm.out" 2>&1 || rc=$?
cat "$WORK/confirm.out"
expect_current 1 "fallback boot"
[[ "$rc" == 7 ]] || { echo "FAIL: confirm ended with $rc on the fallback boot, expected 7"; exit 1; }
grep -q 'generation 2 did not boot: generation 1 is running instead' "$WORK/confirm.out" \
  || { echo "FAIL: confirm does not say which generation failed"; exit 1; }
[[ ! -f "$STATE/staged-next" ]] || { echo "FAIL: the failed generation is still staged"; exit 1; }
LISTED="$("$BIN" list --state-dir "$STATE")"
grep -q 'generation 2 .*(did not boot)' <<<"$LISTED" \
  || { echo "FAIL: list does not mark generation 2"; exit 1; }
grep -q 'set default="reproos-gen-1"' "$BOOT/grub/grub.cfg" \
  || { echo "FAIL: the GRUB default is not back on generation 1"; exit 1; }

echo "=== the same configuration again: apply says that nothing will boot it ==="
AGAIN="$(apply_config "$CFG_B" 1700002000)"
grep -q 'neither confirmed nor staged' <<<"$AGAIN" \
  || { echo "FAIL: apply does not say that generation 2 is not staged"; exit 1; }

echo "=== a second try that boots confirms generation 2 ==="
"$BIN" switch 2 --force-reboot --state-dir "$STATE" --boot-dir "$BOOT" \
  --runtime-dir "$RUN" --skip-unit-restart
expect_current 1 "generation 2 staged again"
confirm_state
expect_current 2 "ordinary boot of generation 2"

echo "=== confirm waits for an apply of this host, and says so ==="
if command -v flock >/dev/null && [[ "$(id -u)" != 0 ]]; then
  "$BIN" switch 1 --force-reboot --state-dir "$STATE" --boot-dir "$BOOT" \
    --runtime-dir "$RUN" --skip-unit-restart >/dev/null
  boot_entry
  exec 9> "$WORK/host.lock"
  flock 9
  rc=0
  REPRO_HOST_APPLY_LOCK="$WORK/host.lock" REPRO_HOST_APPLY_LOCK_WAIT_SECONDS=0 \
    confirm_boot || rc=$?
  exec 9>&-
  [[ "$rc" == 6 ]] || { echo "FAIL: confirm ended with $rc under a held host lock, expected 6"; exit 1; }
  expect_current 2 "held host lock"
else
  echo "not checked: needs flock, and an account that is not root"
fi

echo "PASS: t_b3_fallback_boot_does_not_confirm.sh"
