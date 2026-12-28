#!/usr/bin/env bash
# Shared helpers for the B3 integration tests.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/_b3_common.sh"
#
# Exports:
#   REPRO_ROOT
#   BIN
#   CONFIG_A          -- the sample config (the "from-source" baseline)
#   make_workspace LABEL  -> echoes a fresh temp dir; sets STATE / BOOT / RUN
#   apply_only FILE TS    -- run `reproos-rebuild apply --yes`
#   plant_boot_files      -- replace the placeholders that apply records by
#                            the least that counts as a kernel and an initramfs
#   apply_config FILE TS  -- both of them
#   boot_entry [ID]       -- simulate a reboot into GRUB entry ID (default:
#                            the menu's own default entry)
#   confirm_boot          -- run `reproos-rebuild confirm` in that boot
#   confirm_state         -- reboot into the default entry and confirm
#   expect_current N WHY  -- fail unless generation N is the confirmed one

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPRO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

BIN="$REPRO_ROOT/apps/reproos-rebuild/reproos_rebuild"
case "$(uname -s)" in
  CYGWIN*|MINGW*|MSYS*) BIN="$BIN.exe" ;;
esac
if [[ ! -x "$BIN" ]]; then
  (cd "$REPRO_ROOT" && nim c --hints:off --warnings:off \
    apps/reproos-rebuild/reproos_rebuild.nim >/dev/null)
fi
[[ -x "$BIN" ]] || { echo "FAIL: reproos-rebuild binary not built at $BIN"; exit 1; }

CONFIG_A="$REPRO_ROOT/recipes/reproos-sample-config/configuration.nim"
[[ -f "$CONFIG_A" ]] || { echo "FAIL: sample config not at $CONFIG_A"; exit 1; }

make_workspace() {
  # Sets WORK / STATE / BOOT / RUN in the caller's shell. Do NOT
  # invoke via command substitution — the subshell would discard the
  # variable assignments.
  local label="$1"
  WORK="$(mktemp -d -t "reproos-${label}.XXXXXX")"
  STATE="$WORK/state"
  BOOT="$WORK/boot"
  RUN="$WORK/run"
  mkdir -p "$STATE" "$BOOT" "$RUN"
}

apply_only() {
  local cfg="$1"
  local ts="$2"
  "$BIN" apply \
    --config "$cfg" \
    --state-dir "$STATE" \
    --boot-dir "$BOOT" \
    --runtime-dir "$RUN" \
    --activation-ts "$ts" \
    --yes
}

plant_boot_files() {
  local gen
  for gen in "$STATE"/generations/*/; do
    [[ -f "${gen}manifest.txt" ]] || continue
    { head -c 510 /dev/zero; printf '\x55\xaa..HdrS'; } > "${gen}boot/vmlinuz"
    printf '070701' > "${gen}boot/initrd.img"
  done
}

apply_config() {
  apply_only "$@"
  plant_boot_files
}

boot_entry() {
  # What the kernel gets from GRUB: the arguments of the entry's `linux`
  # line. Each call is a new boot, so it has a new boot id.
  local grub_cfg="$BOOT/grub/grub.cfg" id="${1:-}" args
  if [[ -z "$id" ]]; then
    id="$(sed -n 's/^set default="\(.*\)"$/\1/p' "$grub_cfg")"
  fi
  args="$(sed -n "/--id '$id'/,/^}/s/^ *linux  *[^ ]* //p" "$grub_cfg")"
  [[ -n "$args" ]] || { echo "FAIL: no GRUB entry '$id' to boot"; exit 1; }
  printf '%s\n' "$args" > "$WORK/cmdline"
  BOOT_COUNT=$(( ${BOOT_COUNT:-0} + 1 ))
  printf 'simulated-boot-%s\n' "$BOOT_COUNT" > "$WORK/boot-id"
}

confirm_boot() {
  "$BIN" confirm --state-dir "$STATE" --boot-dir "$BOOT" \
    --cmdline-file "$WORK/cmdline" --boot-id-file "$WORK/boot-id"
}

confirm_state() {
  boot_entry
  confirm_boot || { echo "FAIL: confirm ended with $? after a boot of the default entry"; exit 1; }
}

expect_current() {
  local now
  now="$("$BIN" list --state-dir "$STATE" \
    | sed -n 's/^ *\* *generation \([0-9]*\) .*/\1/p')"
  [[ "$now" == "$1" ]] \
    || { echo "FAIL: $2: confirmed generation is '${now:-none}', expected '${1:-none}'"; exit 1; }
}

# Service-only config B: same kernel + cmdline as A but enables
# systemd-resolved.
write_config_service_only() {
  local out="$1"
  cat > "$out" <<'EOF'
system reproosSampleConfig:
  kernel = reproosKernel

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    enable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
EOF
}

# Kernel-changing config C: different kernel + a quieter cmdline.
write_config_kernel_change() {
  local out="$1"
  cat > "$out" <<'EOF'
system reproosSampleConfig:
  kernel = reproosKernelHardened

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
    "audit=1",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    disable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
EOF
}
