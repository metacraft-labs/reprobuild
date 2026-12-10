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
#   apply_config FILE TS  -- run `reproos-rebuild apply --yes`
#   confirm_state         -- simulate a successful boot of the GRUB
#                            default entry and run `reproos-rebuild confirm`
#   grub_entry_cmdline ID -- the kernel command line of a GRUB entry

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

apply_config() {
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

# grub_entry_cmdline ENTRY_ID: the kernel command line the GRUB menu
# entry with `--id 'ENTRY_ID'` in $BOOT/grub/grub.cfg boots with (the
# arguments after the kernel path on its `linux` line).
grub_entry_cmdline() {
  local id="$1"
  local line
  line="$(awk -v want="--id '$id'" '
    index($0, "menuentry ") == 1 && index($0, want) > 0 { inside = 1; next }
    inside && $1 == "linux" { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }
    inside && $1 == "}" { exit }
  ' "$BOOT/grub/grub.cfg")"
  [[ -n "$line" ]] || { echo "FAIL: no linux line for GRUB entry '$id'" >&2; return 1; }
  printf '%s\n' "$line"
}

# confirm_state: simulate a successful boot of the GRUB default entry
# (the staged generation, if one is staged) and run what
# reproos-confirm-generation.service runs on it. The entry's kernel
# command line stands in for /proc/cmdline.
confirm_state() {
  local default_id cmdline_file
  default_id="$(sed -n 's/^set default="\(.*\)"$/\1/p' "$BOOT/grub/grub.cfg")"
  cmdline_file="$WORK/booted-cmdline"
  grub_entry_cmdline "$default_id" > "$cmdline_file"
  REPROOS_KERNEL_CMDLINE_FILE="$cmdline_file" \
    "$BIN" confirm --state-dir "$STATE" --boot-dir "$BOOT"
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
