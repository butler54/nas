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
#   5. Force HTTPS for the OMV web UI: set OMV's own forcesslonly flag
#      (conf.webadmin) so nginx redirects :80 to https
#   6. Clean up the historic certificate mechanisms (certbot, lego)
#   7. Run verification via the installed tls-cert-verify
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
# A plain `systemctl list-unit-files <name>` exits 0 even when the unit
# does not exist (finding #18), so this guard never fired. Check the
# unit file itself, like patch-minio-unit.sh does.
[ -f "$MINIO_UNIT" ] || die "minio unit not found: ${MINIO_UNIT}"

# ---------------------------------------------------------------------------
# 1. Pre-flight: prove the tailnet can issue certificates before changing
#    anything. Also take a fresh config DB backup for rollback.
# ---------------------------------------------------------------------------
log "pre-flight: testing tailnet certificate issuance"
# The pre-flight key must never live at a fixed, predictable path under
# world-writable /tmp (finding #10): a pre-planted symlink would make
# root write the key (and this script's rm delete files) wherever an
# attacker chose, and an abort between issuance and cleanup abandoned
# the key in /tmp. mktemp -d gives an unpredictable root-only (0700)
# directory, and the EXIT trap removes it on every exit path —
# including the die() calls below — so no key is ever left behind.
preflight_dir="$(mktemp -d)" || die "mktemp failed for the pre-flight directory"
trap 'rm -rf "$preflight_dir"' EXIT
if ! tailscale cert --cert-file "${preflight_dir}/preflight.crt" \
                    --key-file "${preflight_dir}/preflight.key" \
                    "$TS_HOSTNAME" 2>"${preflight_dir}/preflight.err"; then
    cat "${preflight_dir}/preflight.err" >&2
    die "tailscale cert failed — enable HTTPS certificates for the tailnet (admin console → DNS)"
fi
openssl x509 -in "${preflight_dir}/preflight.crt" -noout -subject \
    | grep -q "CN *= *${TS_HOSTNAME}" || die "issued certificate is not for ${TS_HOSTNAME}"
rm -f "${preflight_dir}/preflight.crt" "${preflight_dir}/preflight.key" "${preflight_dir}/preflight.err"

BACKUP="/root/config.xml.pre-tls-$(date +%Y%m%d-%H%M%S)"
cp -a /etc/openmediavault/config.xml "$BACKUP"
log "config DB backed up to ${BACKUP}"

# Prune older pre-tls backups (finding #17): every run took a new copy
# and each one contains a TLS private key, so they accumulated without
# bound. Keep the newest 3 (including the one just taken).
shopt -s nullglob
tls_backups=(/root/config.xml.pre-tls-*)
shopt -u nullglob
if (( ${#tls_backups[@]} > 3 )); then
    # Sort by name, not mtime: cp -a preserves the source config.xml
    # mtime, so two backups taken while config.xml was unchanged share
    # an mtime and mtime ordering would be arbitrary between them. The
    # %Y%m%d-%H%M%S stamp is fixed-width, so lexicographic order is
    # chronological. Filenames in this pattern contain no spaces, so
    # the pipeline is safe; xargs -r is a no-op on empty input.
    printf '%s\n' "${tls_backups[@]}" | sort -r | tail -n +4 | xargs -r rm -f --
    log "pruned $(( ${#tls_backups[@]} - 3 )) old config DB backup(s); keeping the newest 3"
fi

# ---------------------------------------------------------------------------
# 2. Patch the MinIO unit (idempotent): mount the certs directory and
#    pass --certs-dir. The unit is converged by the ansible `minio` role
#    (unmanaged by OMV since the OMV 8 migration) and its template
#    already carries the TLS arguments, so this is a no-op on a
#    converged host. The patcher is a shared script
#    (tls/patch-minio-unit.sh): renew.sh re-runs it weekly, so a unit
#    that lost its TLS arguments self-heals instead of leaving a
#    permanently failing renewal and an HTTP-only MinIO.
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
# 5. Force HTTPS for the OMV web UI (finding #13). nginx serves the UI on
#    both :80 (cleartext, 200, no redirect) and :443, so OMV admin
#    credentials could be posted in plaintext on the LAN and over
#    Tailscale. Set OMV's own "force SSL" flag — the forcessl boolean in
#    the conf.webadmin config DB object — rather than hand-editing
#    the salt-rendered nginx site, so the redirect survives OMV GUI
#    "apply" operations; then salt-deploy nginx to render it. Guarded: if
#    the conf.webadmin model cannot be read (non-OMV system), log
#    a warning and skip — the redirect is a hardening nicety, not a
#    prerequisite.
# ---------------------------------------------------------------------------
webadmin_status=0
webadmin_json="$(omv-confdbadm read conf.webadmin 2>/dev/null)" || webadmin_status=$?
if [ "$webadmin_status" -ne 0 ] \
        || ! printf '%s' "$webadmin_json" | python3 -c 'import json, sys; json.load(sys.stdin)' >/dev/null 2>&1; then
    log "WARNING: conf.webadmin is unreadable; skipping the force-SSL redirect (finding #13 not applied)"
elif printf '%s' "$webadmin_json" | python3 -c 'import json, sys; sys.exit(0 if json.load(sys.stdin).get("forcesslonly") is True else 1)'; then
    log "OMV web UI already forces SSL (forcesslonly is true); nothing to do"
else
    # Same pattern renew.sh uses for the certificate object: read the
    # object, change the field in python, feed the full object back via
    # stdin (`omv-confdbadm update conf.webadmin -`). The model
    # is a single dict, not a list of objects.
    printf '%s' "$webadmin_json" | python3 -c 'import json, sys
obj = json.load(sys.stdin)
obj["forcesslonly"] = True
json.dump(obj, sys.stdout)
' | omv-confdbadm update conf.webadmin -
    omv-salt deploy run nginx >/dev/null
    log "OMV web UI set to force SSL; nginx salt-deployed (plain :80 now redirects to https)"
fi

# ---------------------------------------------------------------------------
# 6. Clean up the historic certificate mechanisms.
# ---------------------------------------------------------------------------
if systemctl is-enabled --quiet certbot.timer 2>/dev/null; then
    systemctl disable --now certbot.timer
    log "certbot.timer disabled"
fi
if dpkg -l certbot 2>/dev/null | grep -q '^ii' \
        || dpkg -l python3-certbot 2>/dev/null | grep -q '^ii'; then
    # Purge python3-certbot in the same step (finding #19): purging
    # only certbot left the library package installed as an orphan.
    # apt-get purge is a no-op for packages that are not installed, so
    # naming both is safe on re-runs.
    DEBIAN_FRONTEND=noninteractive apt-get purge -y certbot python3-certbot >/dev/null
    log "certbot and python3-certbot packages purged"
fi
# Leftover certbot state (finding #19): /var/lib/letsencrypt holds only
# ACME account keys for the dead setup, so plain removal is fine.
if [ -d /var/lib/letsencrypt ]; then
    rm -rf /var/lib/letsencrypt
    log "removed leftover /var/lib/letsencrypt (certbot ACME state)"
fi
if [ -d /root/.lego ]; then
    # Guard before archiving (finding #19): if the RAID is not mounted,
    # install -d would silently create the archive path on the root
    # filesystem and the archive would land on the wrong disk — while
    # /root/.lego is still deleted below. Resolve the filesystem that
    # actually contains the archive dir and require it to be a real
    # (non-root) mount. Note: the archive dir is a subdirectory of the
    # RAID mount, not a mountpoint itself, so findmnt --mountpoint (an
    # exact-match test) would always fail here.
    archive_fs="$(findmnt --noheadings --output TARGET --target "$LEGIO_ARCHIVE_DIR" 2>/dev/null)" \
        || die "archive dir ${LEGIO_ARCHIVE_DIR} is not on a mounted filesystem (RAID not mounted?); refusing to archive"
    [ "$archive_fs" != "/" ] \
        || die "archive dir ${LEGIO_ARCHIVE_DIR} resolves to the root filesystem (RAID not mounted?); refusing to archive"
    install -d "$LEGIO_ARCHIVE_DIR"
    tar czf "${LEGIO_ARCHIVE_DIR}/lego-archive-$(date +%Y%m%d).tgz" -C /root .lego
    rm -rf /root/.lego
    log "historic lego state archived to ${LEGIO_ARCHIVE_DIR} (on ${archive_fs}) and removed"
fi

# ---------------------------------------------------------------------------
# 7. Verify end-to-end, using the installed copy (proves the install too).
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
