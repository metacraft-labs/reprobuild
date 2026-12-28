#!/usr/bin/env bash
# t_b3_menu_that_does_not_boot_is_refused.sh — B3 gate.
#
# `apply` records placeholders instead of kernels. A menu of such entries
# must not replace the one that boots this host: switch, rollback and
# watchdog refuse, say which file it is, and change nothing. The watchdog
# unit then must not reboot, because the same boot would follow.
#
# The menu "that boots" is a planted file in a temporary folder.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_b3_common.sh"

make_workspace b3-unbootable-menu
trap 'rm -rf "$WORK"' EXIT

CFG_B="$WORK/cfgB.nim"; write_config_service_only "$CFG_B"

everything() {
  (cd "$WORK" && find state boot -type f ! -path 'state/locks/*' \
    -exec sha256sum {} + | sort -k2; readlink state/current || true)
}

# Generations 1 and 2 confirmed, 3 staged, none with a real kernel.
apply_only "$CONFIG_A" 1700000000 >/dev/null; confirm_state
apply_only "$CFG_B" 1700001000 >/dev/null; confirm_state
apply_only "$CONFIG_A" 1700002000 >/dev/null
expect_current 2 "two boots"
echo "menuentry 'ReproOS' { linux /vmlinuz }" > "$BOOT/grub/grub.cfg"
BEFORE="$(everything)"

for command in "switch 1" "switch 3 --force-reboot" "rollback" "watchdog"; do
  echo "=== $command is refused ==="
  # shellcheck disable=SC2086  # the command and its arguments
  rc=0; "$BIN" $command --state-dir "$STATE" --boot-dir "$BOOT" \
    --runtime-dir "$RUN" --skip-unit-restart >"$WORK/out" 2>&1 || rc=$?
  cat "$WORK/out"
  [[ "$(everything)" == "$BEFORE" ]] \
    || { echo "FAIL: $command changed the menu or the state although no kernel boots"; exit 1; }
  [[ "$rc" == 8 ]] || { echo "FAIL: $command ended with $rc, expected 8"; exit 1; }
  tr '\\' '/' <"$WORK/out" \
    | grep 'generations/1/boot/vmlinuz is not a Linux kernel' >/dev/null \
    || { echo "FAIL: $command does not say which file is no kernel"; exit 1; }
done

echo "=== confirm says that a new try is refused, and how to drop the staging ==="
echo quiet > "$WORK/cmdline"; echo later-boot > "$WORK/boot-id"
rc=0; confirm_boot >"$WORK/out" 2>&1 || rc=$?
cat "$WORK/out"
[[ "$rc" == 7 ]] || { echo "FAIL: confirm ended with $rc, expected 7"; exit 1; }
grep 'is refused while a recorded generation has no real kernel' "$WORK/out" >/dev/null \
  || { echo "FAIL: confirm recommends a switch that is refused"; exit 1; }
grep "run 'reproos-rebuild switch 2'" "$WORK/out" >/dev/null \
  || { echo "FAIL: confirm does not say how to drop the staged generation"; exit 1; }
"$BIN" switch 2 --state-dir "$STATE" --boot-dir "$BOOT" --runtime-dir "$RUN" \
  --skip-unit-restart \
  || { echo "FAIL: the staged generation cannot be dropped"; exit 1; }
[[ ! -f "$STATE/staged-next" ]] || { echo "FAIL: generation 3 is still staged"; exit 1; }
grep -qx "menuentry 'ReproOS' { linux /vmlinuz }" "$BOOT/grub/grub.cfg" \
  || { echo "FAIL: dropping the staged generation replaced the menu"; exit 1; }

echo "=== control: with real boot files the menu is replaced ==="
plant_boot_files
"$BIN" switch 3 --force-reboot --state-dir "$STATE" --boot-dir "$BOOT" \
  --runtime-dir "$RUN" --skip-unit-restart
grep -q 'set default="reproos-gen-3"' "$BOOT/grub/grub.cfg" \
  || { echo "FAIL: switch did not write the menu although every kernel is real"; exit 1; }

echo "=== the watchdog unit reboots only after a rollback ==="
if [[ "$(uname -s)" == Linux ]]; then
  # The unit's own shell script, with stand-ins for what it calls and no wait.
  STUB="$WORK/stub"; mkdir "$STUB"
  UNIT="$REPRO_ROOT/recipes/reproos-systemd-units/reproos-boot-once-watchdog.service"
  sed -n "/^ExecStart=/,/^'\$/p" "$UNIT" | grep -v '^ *#' \
    | sed -e "1s/^ExecStart=.*/set -u/" -e "\$d" -e 's/\\$//' \
      -e 's/\$\$/$/g' -e 's/%%/%/g' -e 's/ + 60 / + 0 /' \
      -e "s#/usr/local/bin/#$STUB/#" -e "s#/sbin/reboot#$STUB/reboot#" \
    > "$WORK/unit.sh"
  grep -F "$STUB/reboot" "$WORK/unit.sh" >/dev/null \
    || { echo "FAIL: the unit's script was not found"; exit 1; }
  printf '#!/bin/sh\nexit 3\n' > "$STUB/systemctl"
  printf '#!/bin/sh\necho yes > "%s/rebooted"\n' "$STUB" > "$STUB/reboot"
  for answer in 0 8; do
    printf '#!/bin/sh\nexit %s\n' "$answer" > "$STUB/reproos-rebuild"
    chmod +x "$STUB"/*; rm -f "$STUB/rebooted"
    PATH="$STUB:$PATH" sh "$WORK/unit.sh" || true
    rebooted=no; [[ ! -f "$STUB/rebooted" ]] || rebooted=yes
    expected=yes; [[ "$answer" == 0 ]] || expected=no
    [[ "$rebooted" == "$expected" ]] \
      || { echo "FAIL: watchdog ended with $answer; rebooted: $rebooted, expected $expected"; exit 1; }
  done
else
  echo "not checked: the unit is for Linux"
fi

echo "PASS: t_b3_menu_that_does_not_boot_is_refused.sh"
