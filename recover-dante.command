#!/bin/bash
#
# ============================================================================
#  Dante Proxy -- Recovery Tool (for Mac)
# ============================================================================
#
#  WHAT THIS DOES
#    Brings the office SOCKS proxy back online on the UniFi Dream Wall and
#    repairs the auto-start hook, in case it stopped working after a reboot
#    or a UniFi OS update.
#
#  HOW TO USE IT (no technical knowledge needed)
#    1. Make sure this Mac is connected to the office network.
#    2. Double-click this file. A black Terminal window opens.
#         (If macOS says it "cannot be opened", right-click it -> Open -> Open.)
#    3. If it asks for a password, type the Dream Wall's SSH password and press
#       Return. The password stays hidden as you type -- that is normal.
#       (If this Mac already has an SSH key set up, it won't ask.)
#    4. Wait for the green "SUCCESS" message, then press Return to close.
#
#  If you ever see a red "FAILED" message, take a screenshot of the whole
#  window and send it to IT.
#
#  ADVANCED: run it remotely in one line (Mac or Linux) without downloading:
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/davetha/dante-proxy-udw/main/recover-dante.command)"
#  Override the gateway with DANTE_HOST=... in front of that command.
# ============================================================================

set -uo pipefail

# ---- Settings (only change if the gateway address or login differs) --------
HOST="${DANTE_HOST:-192.168.0.1}"
LOGIN="${DANTE_USER:-root}"
MACHINE="debian-custom"
PORT="1088"
# ----------------------------------------------------------------------------

# Pretty output (plain text if the terminal has no color).
if [ -t 1 ]; then
  RED=$'\033[1;31m'; GRN=$'\033[1;32m'; YEL=$'\033[1;33m'; BLD=$'\033[1m'; RST=$'\033[0m'
else
  RED=''; GRN=''; YEL=''; BLD=''; RST=''
fi
line() { printf '%s\n' "------------------------------------------------------------"; }
pause_close() { printf '\n'; read -r -p "Press Return to close this window..." _ || true; }

clear 2>/dev/null || true
printf '%s\n' "${BLD}=== Dante Proxy Recovery ===${RST}"
printf 'Gateway: %s@%s\n' "$LOGIN" "$HOST"
line

# SSH options shared by every connection.
#  - Host-key checks are fully skipped on purpose: this is a recovery tool for a
#    device on a trusted network whose SSH host key CHANGES after firmware
#    updates. Without this, ssh would refuse to connect ("REMOTE HOST
#    IDENTIFICATION HAS CHANGED") and a non-technical user would be stuck.
#  - Nothing is written to ~/.ssh/known_hosts (UserKnownHostsFile=/dev/null).
#  - LogLevel=ERROR hides the cosmetic "Permanently added ..." warning.
# NOTE: indexed arrays + these options work on both macOS (bash 3.2 / BSD ssh)
#       and Linux (bash 4+/5 / OpenSSH).
SSH_BASE=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o GlobalKnownHostsFile=/dev/null
  -o LogLevel=ERROR
  -o ConnectTimeout=10
)

# One SSH login reused for everything (so the password is asked at most once).
# Keep the control-socket path short -- macOS caps unix socket paths at ~104
# chars, and $TMPDIR there is long; /tmp is safe and writable on both OSes.
SOCKET="/tmp/dante-recover.$$.sock"
cleanup() {
  ssh -o ControlPath="$SOCKET" -O exit "$LOGIN@$HOST" >/dev/null 2>&1 || true
  rm -f "$SOCKET" 2>/dev/null || true
}
trap cleanup EXIT

printf '%sConnecting to the gateway...%s\n' "$YEL" "$RST"
printf 'If asked, type the Dream Wall password and press Return (it stays hidden).\n\n'

if ! ssh \
      "${SSH_BASE[@]}" \
      -o ControlMaster=auto \
      -o ControlPath="$SOCKET" \
      -o ControlPersist=600 \
      -o NumberOfPasswordPrompts=3 \
      "$LOGIN@$HOST" 'true'; then
  printf '\n%sFAILED:%s could not connect to %s.\n' "$RED" "$RST" "$HOST"
  printf 'Check that:\n'
  printf '  - this Mac is on the office network, and\n'
  printf '  - the password (or SSH key) is correct.\n'
  pause_close
  exit 1
fi
printf '%sConnected.%s\n' "$GRN" "$RST"
line

# Helper: run a remote command over the already-open connection.
# (Reuses the master socket; SSH_BASE applies if the master ever needs re-dialing.)
run() { ssh "${SSH_BASE[@]}" -o ControlPath="$SOCKET" "$LOGIN@$HOST" "$@"; }

printf 'Restoring the proxy and the auto-start hook (this can take a minute)...\n'

# 1) (Re)create the boot-hook service unit in /etc (survives firmware updates).
if ! run "cat > /etc/systemd/system/udm-boot.service" <<'UDM_UNIT_EOF'
[Unit]
Description=UniFi Common
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=bash -c 'mkdir -p /data/on_boot.d && find -L /data/on_boot.d -mindepth 1 -maxdepth 1 -type f -print0 | sort -z | xargs -0 -r -n 1 -- sh -c '\''if test -x "$0"; then echo "%n: running $0"; "$0"; else case "$0" in *.sh) echo "%n: sourcing $0"; . "$0";; *) echo "%n: ignoring $0";; esac; fi'\'
RemainAfterExit=true

[Install]
WantedBy=multi-user.target
UDM_UNIT_EOF
then
  printf '\n%sFAILED:%s could not write the boot-hook service.\n' "$RED" "$RST"
  pause_close; exit 1
fi

# 2) (Re)create the provisioning script in /data (persists across updates).
if ! run "mkdir -p /data/on_boot.d /data/custom/boot/cache && cat > /data/on_boot.d/10-dante-proxy.sh" <<'DANTE_ONBOOT_EOF'
#!/bin/bash
#
# 10-dante-proxy.sh -- on-boot provisioning for the Dante SOCKS proxy.
#
# WHY THIS EXISTS:
#   This is a UniFi Dream Wall. "/" is an overlay whose writable layer is reset
#   by UniFi OS firmware updates, which wipes any apt-installed package -- in
#   particular `systemd-container` (machinectl / systemd-nspawn). "/data" (the
#   container rootfs) and "/etc" (the .nspawn config) persist. Without this
#   script the "debian-custom" nspawn container -- which runs danted -- stops
#   coming up after every firmware update and has to be re-provisioned by hand.
#
#   Run automatically on every boot by /etc/systemd/system/udm-boot.service,
#   which executes everything in /data/on_boot.d/.
#
set -uo pipefail

MACHINE="debian-custom"
ROOTFS="/data/custom/machines/${MACHINE}"
NSPAWN_CONF="/etc/systemd/nspawn/${MACHINE}.nspawn"
CACHE_DIR="/data/custom/boot/cache"
LOG_FILE="/data/custom/boot/dante-boot.log"
PROXY_PORT=1088

mkdir -p "$(dirname "$LOG_FILE")" "$CACHE_DIR" 2>/dev/null || true

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg" | tee -a "$LOG_FILE"
  logger -t dante-boot "$*" 2>/dev/null || true
}
fail() { log "ERROR: $*"; exit 1; }

log "=== dante-proxy on-boot start ==="

# 0. The container rootfs must exist (it lives on persistent /data).
[ -d "$ROOTFS" ] || fail "container rootfs missing: $ROOTFS"

# 1. Ensure machinectl + systemd-nspawn are available.
#    Primary path: online apt (adapts to current OS libs after an OS upgrade).
#    Fallback: cached .deb installed offline via dpkg.
if ! command -v machinectl >/dev/null 2>&1 || ! command -v systemd-nspawn >/dev/null 2>&1; then
  log "systemd-container missing; installing via apt (primary path)."
  apt-get update >>"$LOG_FILE" 2>&1 || log "apt-get update returned errors; continuing to install attempt."
  if apt-get install -y systemd-container >>"$LOG_FILE" 2>&1; then
    log "apt install of systemd-container succeeded."
    if cp -f /var/cache/apt/archives/systemd-container_*.deb "$CACHE_DIR"/ 2>/dev/null; then
      log "refreshed cached .deb in $CACHE_DIR"
    fi
  else
    log "apt path failed (offline or dependency conflict?); trying cached .deb fallback."
    if ls "$CACHE_DIR"/systemd-container_*.deb >/dev/null 2>&1; then
      if dpkg -i "$CACHE_DIR"/systemd-container_*.deb >>"$LOG_FILE" 2>&1; then
        log "installed systemd-container from cached .deb."
      else
        apt-get install -y -f >>"$LOG_FILE" 2>&1 || true
        command -v machinectl >/dev/null 2>&1 || fail "cached .deb install failed and deps unmet."
        log "installed systemd-container from cached .deb (after -f dependency fixup)."
      fi
    else
      fail "machinectl missing, apt failed, and no cached .deb in $CACHE_DIR."
    fi
  fi
else
  log "systemd-container already present; skipping install."
fi

# 2. Expose the rootfs to machinectl (idempotent).
mkdir -p /var/lib/machines
ln -sfn "$ROOTFS" "/var/lib/machines/${MACHINE}"

# 3. Ensure the nspawn config exists (host networking; boot the container init).
if [ ! -f "$NSPAWN_CONF" ]; then
  log "writing $NSPAWN_CONF"
  mkdir -p "$(dirname "$NSPAWN_CONF")"
  cat > "$NSPAWN_CONF" <<'EOT'
[Exec]
Boot=on
Capability=all
ResolvConf=off

[Network]
Private=off
VirtualEthernet=off
EOT
fi

systemctl daemon-reload 2>/dev/null || true

# 4. Start the container if it is not already running.
if systemctl is-active --quiet "systemd-nspawn@${MACHINE}.service"; then
  log "container ${MACHINE} already running."
else
  rm -f "/var/lib/machines/.#${MACHINE}.lck" "$(dirname "$ROOTFS")/.#${MACHINE}.lck" 2>/dev/null || true
  log "starting container ${MACHINE}."
  machinectl start "$MACHINE" >>"$LOG_FILE" 2>&1 || fail "machinectl start failed."
fi

# 5. Verify danted is actually listening (fail loud, never fake success).
for _ in $(seq 1 15); do
  if ss -tlnp 2>/dev/null | grep -q ":${PROXY_PORT} "; then
    log "OK: dante proxy listening on :${PROXY_PORT}."
    log "=== dante-proxy on-boot done ==="
    exit 0
  fi
  sleep 1
done
fail "danted NOT listening on :${PROXY_PORT} after start (inspect: machinectl status ${MACHINE})."
DANTE_ONBOOT_EOF
then
  printf '\n%sFAILED:%s could not write the provisioning script.\n' "$RED" "$RST"
  pause_close; exit 1
fi

# 3) Make it executable, enable the hook, and run it now.
# Use `restart` (not `start`) so the provisioning script ALWAYS re-runs, even if
# the oneshot unit is still marked active from boot but the proxy has since died.
if ! run "chmod +x /data/on_boot.d/10-dante-proxy.sh && systemctl daemon-reload && systemctl enable udm-boot >/dev/null 2>&1 && systemctl restart udm-boot"; then
  printf '\n%sFAILED:%s the recovery hook ran but reported an error.\n' "$RED" "$RST"
  printf 'Recent log from the gateway:\n'
  run "tail -n 20 /data/custom/boot/dante-boot.log 2>/dev/null" || true
  pause_close; exit 1
fi

# 4) Verify the proxy is actually listening.
line
if run "ss -tlnp 2>/dev/null | grep -q ':${PORT} '"; then
  printf '%sSUCCESS: the Dante proxy is running on port %s.%s\n' "$GRN" "$PORT" "$RST"
  printf 'It will also start automatically on every future boot.\n'
else
  printf '%sFAILED:%s the proxy did not come up on port %s.\n' "$RED" "$RST" "$PORT"
  printf 'Recent log from the gateway:\n'
  run "tail -n 20 /data/custom/boot/dante-boot.log 2>/dev/null" || true
  pause_close
  exit 1
fi

pause_close
exit 0
