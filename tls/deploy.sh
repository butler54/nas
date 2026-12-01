#!/usr/bin/env bash
# deploy.sh — one-time (idempotent) deployment of TLS for nas.story-beta.ts.net.
#
# Runs on the NAS as root, from a checkout of this directory. Steps:
#   1. Pre-flight checks (root, tooling, tailnet HTTPS capability)
#   2. Install + run the MinIO unit patcher (certs volume, --certs-dir)
#   3. Install the renewal + verification scripts, the systemd
#      service/timer, and the failure alerting (OnFailure alert script +
#      template unit, monit check)
#   4. Run the renewal script (installs the initial certificate everywhere,
#      updates the OMV config DB, salt-deploys, restarts MinIO)
#   5. Clean up the historic certificate mechanisms (certbot, lego)
#   6. Run verification via the installed tls-cert-verify
#
# No secrets are stored in this repository; the MinIO unit (which contains
# credentials) is patched in place on the NAS.
set -euo pipefail

TS_HOSTNAME="${TS_HOSTNAME:-nas.story-beta.ts.net}"
MINIO_UNIT="/etc/systemd/system/container-minio-app.service"
PATCHER_INSTALL_PATH="/usr/local/sbin/tls-patch-minio-unit"
RENEW_INSTALL_PATH="/usr/local/sbin/tls-cert-renew.sh"
VERIFY_INSTALL_PATH="/usr/local/sbin/tls-cert-verify"
ALERT_INSTALL_PATH="/usr/local/sbin/tls-cert-alert.sh"
ALERT_MARKER_FILE="/var/lib/tls-renew/FAILED"
SCRIPT_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
# Where historic lego state gets archived (RAID-backed backup area).
LEGIO_ARCHIVE_DIR="/srv/dev-disk-by-uuid-b2ba6950-2f88-441c-b297-959b469c8b9c/os_upgrade_backup"

log() { printf '[deploy] %s\n' "$*"; }
die() { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"
command -v tailscale >/dev/null 2>&1 || die "tailscale is not installed"
command -v omv-confdbadm >/dev/null 2>&1 || die "omv-confdbadm not found (not an OMV system?)"
command -v openssl >/dev/null 2>&1 || die "openssl not installed"
systemctl list-unit-files "${MINIO_UNIT##*/}" >/dev/null 2>&1 || die "minio unit not found: ${MINIO_UNIT##*/}"

# ---------------------------------------------------------------------------
# 1. Pre-flight: prove the tailnet can issue certificates before changing
#    anything. Also take a fresh config DB backup for rollback.
# ---------------------------------------------------------------------------
log "pre-flight: testing tailnet certificate issuance"
if ! tailscale cert --cert-file /tmp/tls-deploy-preflight.crt \
                    --key-file /tmp/tls-deploy-preflight.key \
                    "$TS_HOSTNAME" 2>/tmp/tls-deploy-preflight.err; then
    cat /tmp/tls-deploy-preflight.err >&2
    die "tailscale cert failed — enable HTTPS certificates for the tailnet (admin console → DNS)"
fi
openssl x509 -in /tmp/tls-deploy-preflight.crt -noout -subject \
    | grep -q "CN *= *${TS_HOSTNAME}" || die "issued certificate is not for ${TS_HOSTNAME}"
rm -f /tmp/tls-deploy-preflight.crt /tmp/tls-deploy-preflight.key /tmp/tls-deploy-preflight.err

BACKUP="/root/config.xml.pre-tls-$(date +%Y%m%d-%H%M%S)"
cp -a /etc/openmediavault/config.xml "$BACKUP"
log "config DB backed up to ${BACKUP}"

# ---------------------------------------------------------------------------
# 2. Patch the MinIO unit (idempotent): mount the certs directory and
#    pass --certs-dir. The unit is standalone (unmanaged by OMV) since
#    the OMV 8 migration, so editing it is safe. The patcher is a shared
#    script (tls/patch-minio-unit.sh): renew.sh re-runs it weekly, so a
#    unit regenerated without its TLS arguments self-heals instead of
#    leaving a permanently failing renewal and an HTTP-only MinIO.
# ---------------------------------------------------------------------------
install -m 700 "${SCRIPT_SRC_DIR}/patch-minio-unit.sh" "$PATCHER_INSTALL_PATH"
"$PATCHER_INSTALL_PATH" || die "minio unit patcher failed (see message above)"
log "minio unit patched (restart happens after the certificate is installed)"

# ---------------------------------------------------------------------------
# 3. Install the renewal automation.
# ---------------------------------------------------------------------------
install -m 700 "${SCRIPT_SRC_DIR}/renew.sh" "$RENEW_INSTALL_PATH"
install -m 700 "${SCRIPT_SRC_DIR}/verify.sh" "$VERIFY_INSTALL_PATH"
install -m 700 "${SCRIPT_SRC_DIR}/tls-cert-alert.sh" "$ALERT_INSTALL_PATH"
install -m 644 "${SCRIPT_SRC_DIR}/tailscale-cert-renew.service" /etc/systemd/system/
install -m 644 "${SCRIPT_SRC_DIR}/tailscale-cert-renew.timer" /etc/systemd/system/
install -m 644 "${SCRIPT_SRC_DIR}/tls-cert-alert@.service" /etc/systemd/system/
install -m 644 "${SCRIPT_SRC_DIR}/monit-tls-cert.conf" /etc/monit/conf.d/tls-cert.conf
systemctl daemon-reload
systemctl enable --now tailscale-cert-renew.timer >/dev/null
log "renewal timer installed, enabled and started"
# Pick up the monit check; older monit packages map reload to restart.
systemctl reload monit || systemctl restart monit
log "monit tls-cert-verify check installed and monit reloaded"

# ---------------------------------------------------------------------------
# 4. Run the renewal script — performs the initial certificate installation
#    (OMV config DB, salt deploy, cert files, MinIO restart).
# ---------------------------------------------------------------------------
TS_HOSTNAME="$TS_HOSTNAME" "$RENEW_INSTALL_PATH"

# ---------------------------------------------------------------------------
# 5. Clean up the historic certificate mechanisms.
# ---------------------------------------------------------------------------
if systemctl is-enabled --quiet certbot.timer 2>/dev/null; then
    systemctl disable --now certbot.timer
    log "certbot.timer disabled"
fi
if dpkg -l certbot 2>/dev/null | grep -q '^ii'; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y certbot >/dev/null
    log "certbot package purged"
fi
if [ -d /root/.lego ]; then
    install -d "$LEGIO_ARCHIVE_DIR"
    tar czf "${LEGIO_ARCHIVE_DIR}/lego-archive-$(date +%Y%m%d).tgz" -C /root .lego
    rm -rf /root/.lego
    log "historic lego state archived to ${LEGIO_ARCHIVE_DIR} and removed"
fi

# ---------------------------------------------------------------------------
# 6. Verify end-to-end, using the installed copy (proves the install too).
# ---------------------------------------------------------------------------
if TS_HOSTNAME="$TS_HOSTNAME" "$VERIFY_INSTALL_PATH"; then
    log "end-to-end verification passed"
else
    die "end-to-end verification failed (see FAIL lines above)"
fi

# Only now, with a known-good deployment, is a previously recorded
# renewal failure resolved: clear the marker. Failed renewals write it;
# deploy.sh must never clear it mid-deploy.
rm -f "$ALERT_MARKER_FILE"
log "stale failure marker cleared (if any)"

log "deployment complete"
