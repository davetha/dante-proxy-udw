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
# RECOVERY AFTER A MAJOR UniFi OS UPGRADE:
#   The udm-boot.service unit lives in /etc and normally survives updates. If a
#   major OS jump clears it (proxy down, `systemctl status udm-boot` missing),
#   re-run the installer steps documented in /data/custom/boot/README.md.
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
    # Keep the offline fallback fresh (best effort).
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
  # Remove any stale nspawn lock left by an unclean shutdown (safe: not running).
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
