#!/usr/bin/env bash
set -euo pipefail

# Manage drop-in mitigations and crash diagnostics for NVIDIA cold-boot lockups
# on Omarchy + Limine (Razer Blade 15 RZ09-0409, RTX 3080 Mobile / nvidia-open).
#
# Drop-ins managed (existing Omarchy configs are never modified):
#   1. /etc/modprobe.d/99-nvidia-init-fix.conf
#        - Disables unused nvidia_drm fbdev (i915 owns fb0)
#        - Defers GPU/GSP init out of synchronous PCI probe (NVreg_GpuInitOnProbe=0)
#   2. /etc/limine-entry-tool.d/99-crash-diagnostics.conf
#        - Enables EFI pstore + NMI/softlockup/hung-task panic to capture backtraces
#   3. /etc/sysctl.d/99-crash-diagnostics.conf
#        - Lowers hung-task panic threshold to 20s (applied before nvidia loads)

readonly MODPROBE_TARGET="/etc/modprobe.d/99-nvidia-init-fix.conf"
readonly LIMINE_TARGET="/etc/limine-entry-tool.d/99-crash-diagnostics.conf"
readonly SYSCTL_TARGET="/etc/sysctl.d/99-crash-diagnostics.conf"

ACTION=""
PREVIEW=0
SCOPE="all" # all | nvidia | diagnostics
STAGE_DIR=""

usage() {
  cat <<'EOF'
Usage:
  nvidia-boot-fix.sh [apply|revert|status] [OPTIONS]
  nvidia-boot-fix.sh --preview [OPTIONS]

Actions:
  apply               Install managed drop-in files and rebuild UKI if changed
  revert              Remove managed drop-in files and rebuild UKI if changed
  status              Show on-disk drop-in status and live kernel/driver state

Options:
  --preview           Run preflight checks and stage files without modifying /etc
                      or invoking sudo (defaults to 'apply' if no action given)
  --only-nvidia       Only manage /etc/modprobe.d/99-nvidia-init-fix.conf
  --only-diagnostics  Only manage Limine + sysctl crash diagnostic drop-ins
  -h, --help          Show this help message

Notes:
  - status and --preview run completely as a non-admin user without sudo.
  - apply and revert are idempotent and only invoke sudo for changed files.
EOF
}

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

err() {
  printf 'ERROR: %s\n' "$*" >&2
}

cleanup() {
  if [[ "$PREVIEW" -eq 0 && -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
    rm -rf -- "$STAGE_DIR"
  fi
}
trap cleanup EXIT

run_priv() {
  if [[ "$PREVIEW" -eq 1 ]]; then
    printf '  [preview] would run: sudo'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi

  if [[ "$EUID" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

render_modprobe() {
  cat <<'EOF'
# Managed by nvidia-boot-fix.sh
# Composes after /etc/modprobe.d/nvidia.conf (modeset=1).
# Avoids unused fb1 framebuffer probing (i915 owns fb0) and defers full
# GPU/GSP initialization out of synchronous PCI probe during udev coldplug.
options nvidia_drm fbdev=0
options nvidia NVreg_GpuInitOnProbe=0
EOF
}

render_limine() {
  cat <<'EOF'
# Managed by nvidia-boot-fix.sh
# Capture kernel lockup/deadlock backtraces into EFI pstore + drm_panic.
KERNEL_CMDLINE[default]+=" efi_pstore.pstore_disable=0 nmi_watchdog=panic,1 softlockup_panic=1 hung_task_panic=1"
EOF
}

render_sysctl() {
  cat <<'EOF'
# Managed by nvidia-boot-fix.sh
# Trigger hung-task panic after 20s instead of the 120s default.
kernel.hung_task_timeout_secs = 20
EOF
}

want_nvidia() {
  [[ "$SCOPE" == "all" || "$SCOPE" == "nvidia" ]]
}

want_diagnostics() {
  [[ "$SCOPE" == "all" || "$SCOPE" == "diagnostics" ]]
}

preflight() {
  local failures=0
  log "==> Running preflight checks (non-admin)"

  local cmd
  for cmd in diff cmp install modinfo sysctl limine-mkinitcpio; do
    if command -v "$cmd" >/dev/null 2>&1; then
      log "  [ok] command: $cmd ($(command -v "$cmd"))"
    else
      err "missing required command: $cmd"
      failures=$((failures + 1))
    fi
  done

  if want_nvidia; then
    if [[ -d /etc/modprobe.d ]]; then
      log "  [ok] directory: /etc/modprobe.d"
    else
      err "missing directory: /etc/modprobe.d"
      failures=$((failures + 1))
    fi

    if [[ -f /etc/modprobe.d/nvidia.conf ]]; then
      log "  [ok] base config: /etc/modprobe.d/nvidia.conf"
    else
      warn "/etc/modprobe.d/nvidia.conf not found (modeset=1 base config missing?)"
    fi

    if modinfo -F parm nvidia_drm 2>/dev/null | grep -q '^fbdev:'; then
      log "  [ok] nvidia_drm supports 'fbdev' parameter"
    else
      err "nvidia_drm module does not advertise 'fbdev' parameter"
      failures=$((failures + 1))
    fi

    if modinfo -F parm nvidia 2>/dev/null | grep -q '^NVreg_GpuInitOnProbe:'; then
      log "  [ok] nvidia supports 'NVreg_GpuInitOnProbe' parameter"
    else
      err "nvidia module does not advertise 'NVreg_GpuInitOnProbe' parameter"
      failures=$((failures + 1))
    fi
  fi

  if want_diagnostics; then
    local dir
    for dir in /etc/limine-entry-tool.d /etc/sysctl.d; do
      if [[ -d "$dir" ]]; then
        log "  [ok] directory: $dir"
      else
        err "missing directory: $dir"
        failures=$((failures + 1))
      fi
    done

    if [[ -f /etc/limine-entry-tool.d/omarchy-defaults.conf ]]; then
      log "  [ok] base config: /etc/limine-entry-tool.d/omarchy-defaults.conf"
    else
      warn "/etc/limine-entry-tool.d/omarchy-defaults.conf not found"
    fi

    local knob
    for knob in \
      /sys/module/efi_pstore/parameters/pstore_disable \
      /proc/sys/kernel/nmi_watchdog \
      /proc/sys/kernel/hardlockup_panic \
      /proc/sys/kernel/softlockup_panic \
      /proc/sys/kernel/hung_task_panic \
      /proc/sys/kernel/hung_task_timeout_secs; do
      if [[ -e "$knob" ]]; then
        log "  [ok] kernel knob: $knob"
      else
        err "missing expected kernel knob: $knob"
        failures=$((failures + 1))
      fi
    done
  fi

  if [[ "$failures" -gt 0 ]]; then
    err "preflight failed with $failures error(s); aborting."
    exit 1
  fi

  log "==> Preflight passed"
}

prepare_files() {
  if [[ "$PREVIEW" -eq 1 ]]; then
    STAGE_DIR="$(mktemp -d /tmp/nvidia-boot-fix-preview.XXXXXX)"
  else
    STAGE_DIR="$(mktemp -d /tmp/nvidia-boot-fix.XXXXXX)"
  fi

  log "==> Preparing drop-in files in $STAGE_DIR"

  if want_nvidia; then
    mkdir -p "$STAGE_DIR/etc/modprobe.d"
    render_modprobe >"$STAGE_DIR$MODPROBE_TARGET"
    chmod 644 "$STAGE_DIR$MODPROBE_TARGET"
    log "  [staged] $STAGE_DIR$MODPROBE_TARGET"
  fi

  if want_diagnostics; then
    mkdir -p "$STAGE_DIR/etc/limine-entry-tool.d" "$STAGE_DIR/etc/sysctl.d"
    render_limine >"$STAGE_DIR$LIMINE_TARGET"
    chmod 644 "$STAGE_DIR$LIMINE_TARGET"
    bash -n "$STAGE_DIR$LIMINE_TARGET"
    log "  [staged] $STAGE_DIR$LIMINE_TARGET (shell syntax ok)"

    render_sysctl >"$STAGE_DIR$SYSCTL_TARGET"
    chmod 644 "$STAGE_DIR$SYSCTL_TARGET"
    log "  [staged] $STAGE_DIR$SYSCTL_TARGET"
  fi
}

show_diff() {
  local current="$1"
  local staged="$2"

  if [[ -f "$current" ]]; then
    diff -u --label "$current (current)" --label "$current (staged)" "$current" "$staged" || true
  else
    diff -u --label "/dev/null (not installed)" --label "$current (staged)" /dev/null "$staged" || true
  fi
}

install_dropin() {
  local target="$1"
  local staged="$STAGE_DIR$target"

  if [[ -f "$target" ]] && cmp -s "$target" "$staged"; then
    log "  [unchanged] $target"
    return 1
  fi

  if [[ "$PREVIEW" -eq 1 ]]; then
    log "  [would update] $target"
    show_diff "$target" "$staged"
    run_priv install -Dm644 "$staged" "$target"
  else
    log "  [updating] $target"
    run_priv install -Dm644 "$staged" "$target"
  fi
  return 0
}

remove_dropin() {
  local target="$1"

  if [[ ! -e "$target" ]]; then
    log "  [absent] $target"
    return 1
  fi

  if [[ "$PREVIEW" -eq 1 ]]; then
    log "  [would remove] $target"
    diff -u --label "$target (current)" --label "/dev/null (removed)" "$target" /dev/null || true
    run_priv rm -f -- "$target"
  else
    log "  [removing] $target"
    run_priv rm -f -- "$target"
  fi
  return 0
}

do_apply() {
  preflight
  prepare_files

  local uki_needed=0
  local sysctl_needed=0

  log "==> Evaluating changes"

  if want_nvidia; then
    if install_dropin "$MODPROBE_TARGET"; then
      uki_needed=1
    fi
  fi

  if want_diagnostics; then
    if install_dropin "$LIMINE_TARGET"; then
      uki_needed=1
    fi
    if install_dropin "$SYSCTL_TARGET"; then
      sysctl_needed=1
    fi
  fi

  if [[ "$sysctl_needed" -eq 1 ]]; then
    log "==> Reloading sysctl"
    run_priv sysctl --system
  fi

  if [[ "$uki_needed" -eq 1 ]]; then
    log "==> Rebuilding Limine UKI"
    run_priv limine-mkinitcpio
  fi

  if [[ "$PREVIEW" -eq 1 ]]; then
    log ""
    log "Preview complete. No system files were modified and sudo was not invoked."
    log "Prepared files kept for inspection in: $STAGE_DIR"
  elif [[ "$uki_needed" -eq 0 && "$sysctl_needed" -eq 0 ]]; then
    log "==> Already up to date; nothing changed."
  else
    log "==> Done. Reboot to activate kernel command-line and NVIDIA module options."
  fi
}

do_revert() {
  preflight

  local uki_needed=0
  local sysctl_needed=0

  log "==> Evaluating removals"

  if want_nvidia; then
    if remove_dropin "$MODPROBE_TARGET"; then
      uki_needed=1
    fi
  fi

  if want_diagnostics; then
    if remove_dropin "$LIMINE_TARGET"; then
      uki_needed=1
    fi
    if remove_dropin "$SYSCTL_TARGET"; then
      sysctl_needed=1
    fi
  fi

  if [[ "$sysctl_needed" -eq 1 ]]; then
    log "==> Resetting hung_task_timeout_secs to default (120)"
    run_priv sysctl -w kernel.hung_task_timeout_secs=120
  fi

  if [[ "$uki_needed" -eq 1 ]]; then
    log "==> Rebuilding Limine UKI"
    run_priv limine-mkinitcpio
  fi

  if [[ "$PREVIEW" -eq 1 ]]; then
    log ""
    log "Preview complete. No system files were modified and sudo was not invoked."
  elif [[ "$uki_needed" -eq 0 && "$sysctl_needed" -eq 0 ]]; then
    log "==> Nothing to revert; none of the managed drop-ins are installed."
  else
    log "==> Reverted. Reboot to restore default boot parameters and NVIDIA probe behavior."
  fi
}

check_file_status() {
  local target="$1"
  local render_fn="$2"
  local tmp

  if [[ ! -f "$target" ]]; then
    printf '  %-50s not installed\n' "$target"
    return
  fi

  tmp="$(mktemp)"
  "$render_fn" >"$tmp"
  if cmp -s "$target" "$tmp"; then
    printf '  %-50s installed (matches)\n' "$target"
  else
    printf '  %-50s installed (DIFFERS)\n' "$target"
  fi
  rm -f -- "$tmp"
}

read_val() {
  local path="$1"
  if [[ -r "$path" ]]; then
    cat "$path"
  else
    printf '(unreadable)'
  fi
}

do_status() {
  log "==> Managed drop-in files"
  check_file_status "$MODPROBE_TARGET" render_modprobe
  check_file_status "$LIMINE_TARGET" render_limine
  check_file_status "$SYSCTL_TARGET" render_sysctl

  log ""
  log "==> Live NVIDIA runtime state"
  if [[ -r /proc/driver/nvidia/params ]]; then
    local probe_val
    probe_val="$(awk -F': ' '/^GpuInitOnProbe:/ {print $2}' /proc/driver/nvidia/params)"
    printf '  %-38s %s (desired: 0)\n' "NVreg_GpuInitOnProbe:" "${probe_val:-unknown}"
  else
    printf '  %-38s %s\n' "NVreg_GpuInitOnProbe:" "(nvidia not loaded)"
  fi
  printf '  %-38s %s (desired: N)\n' "nvidia_drm.fbdev:" "$(read_val /sys/module/nvidia_drm/parameters/fbdev)"
  printf '  %-38s %s (desired: Y)\n' "nvidia_drm.modeset:" "$(read_val /sys/module/nvidia_drm/parameters/modeset)"

  log ""
  log "==> Live crash-diagnostic runtime state"
  printf '  %-38s %s (desired: N)\n' "efi_pstore.pstore_disable:" "$(read_val /sys/module/efi_pstore/parameters/pstore_disable)"
  printf '  %-38s %s (desired: 1)\n' "kernel.nmi_watchdog:" "$(read_val /proc/sys/kernel/nmi_watchdog)"
  printf '  %-38s %s (desired: 1)\n' "kernel.hardlockup_panic:" "$(read_val /proc/sys/kernel/hardlockup_panic)"
  printf '  %-38s %s (desired: 1)\n' "kernel.softlockup_panic:" "$(read_val /proc/sys/kernel/softlockup_panic)"
  printf '  %-38s %s (desired: 1)\n' "kernel.hung_task_panic:" "$(read_val /proc/sys/kernel/hung_task_panic)"
  printf '  %-38s %s (desired: 20)\n' "kernel.hung_task_timeout_secs:" "$(read_val /proc/sys/kernel/hung_task_timeout_secs)"

  log ""
  log "==> Saved pstore dumps (/sys/fs/pstore)"
  if [[ -d /sys/fs/pstore ]]; then
    local entries
    entries="$(find /sys/fs/pstore -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    if [[ -n "$entries" ]]; then
      printf '%s\n' "$entries" | sed 's/^/  /'
    else
      log "  (none)"
    fi
  else
    log "  (/sys/fs/pstore not mounted)"
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      apply | revert | status)
        if [[ -n "$ACTION" ]]; then
          err "multiple actions specified: '$ACTION' and '$1'"
          exit 2
        fi
        ACTION="$1"
        ;;
      --preview)
        PREVIEW=1
        ;;
      --only-nvidia)
        SCOPE="nvidia"
        ;;
      --only-diagnostics)
        SCOPE="diagnostics"
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        err "unknown argument: $1"
        usage >&2
        exit 2
        ;;
    esac
    shift
  done

  if [[ -z "$ACTION" ]]; then
    if [[ "$PREVIEW" -eq 1 ]]; then
      ACTION="apply"
    else
      usage
      exit 2
    fi
  fi
}

main() {
  parse_args "$@"

  case "$ACTION" in
    apply) do_apply ;;
    revert) do_revert ;;
    status) do_status ;;
  esac
}

main "$@"
