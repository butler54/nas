#!/usr/bin/env bash
# renew.sh — ensure the Tailscale-issued Let's Encrypt certificate for
# nas.story-beta.ts.net is installed and served by OMV (nginx) and MinIO.
#
# No-ops unless end-state actually differs from the staged certificate.
# Change detection is end-state based (files, OMV config DB, and what
# MinIO is currently serving), so a partially-failed previous run
# self-heals on the next invocation.
#
# Installed by deploy.sh to /usr/local/sbin/tls-cert-renew.sh and invoked
# weekly by tailscale-cert-renew.timer.
#
# Exit codes: 0 = success (renewed or no change), 1 = failure (unit fails,
# visible via systemctl/journald).
set -euo pipefail

TS_HOSTNAME="${TS_HOSTNAME:-nas.story-beta.ts.net}"
CERT_ROOT="/etc/tailscale-certs"
STAGING_DIR="${CERT_ROOT}/staging"
MINIO_CERT_DIR="${CERT_ROOT}/minio"
PRIMARY_CRT="${CERT_ROOT}/${TS_HOSTNAME}.crt"
PRIMARY_KEY="${CERT_ROOT}/${TS_HOSTNAME}.key"
OMV_CERT_MODEL="conf.system.certificate.ssl"
CERT_COMMENT="Tailscale (Let's Encrypt) ${TS_HOSTNAME} - auto-renewed"
MINIO_UNIT="container-minio-app.service"
# Fail safe if the certificate is about to expire sooner than this.
MIN_DAYS_REMAINING=14

log() { printf '[tls-renew] %s\n' "$*"; }
die() { printf '[tls-renew] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

fingerprint() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

# ---------------------------------------------------------------------------
# 1. Fetch the current certificate into staging.
#    `tailscale cert` is a no-op fetch (cached cert) unless <30 days remain,
#    so weekly runs are safe and within Let's Encrypt rate limits.
# ---------------------------------------------------------------------------
tailscale status --peers=false >/dev/null 2>&1 || die "tailscaled is not healthy; aborting without touching anything"

install -d -m 700 "$STAGING_DIR"
if ! tailscale cert --cert-file "${STAGING_DIR}/server.crt" \
                    --key-file "${STAGING_DIR}/server.key" \
                    "$TS_HOSTNAME"; then
    die "tailscale cert failed (is HTTPS enabled for the tailnet?)"
fi

openssl x509 -in "${STAGING_DIR}/server.crt" -noout -checkend $((MIN_DAYS_REMAINING * 86400)) \
    || die "staged certificate expires within ${MIN_DAYS_REMAINING} days"

STAGED_FP="$(fingerprint "${STAGING_DIR}/server.crt")"

# ---------------------------------------------------------------------------
# 2. End-state change detection: staged certificate vs (a) installed files,
#    (b) OMV config DB, (c) the certificate MinIO is currently serving.
# ---------------------------------------------------------------------------
needs_install=0

if [ ! -f "$PRIMARY_CRT" ] || [ "$(fingerprint "$PRIMARY_CRT")" != "$STAGED_FP" ]; then
    needs_install=1
    log "installed certificate file differs from staged"
fi

db_differs=$(python3 - "$OMV_CERT_MODEL" "$PRIMARY_CRT" <<'PY'
import json
import subprocess
import sys

model, crt_path = sys.argv[1:3]
try:
    obj = json.loads(subprocess.check_output(["omv-confdbadm", "read", model]))[0]
except Exception:
    sys.exit("yes")
with open(crt_path) as f:
    disk = f.read()
sys.exit(0 if obj["certificate"].strip() in disk else 1)
PY
) && db_differs="" || db_differs="yes"
if [ -n "$db_differs" ]; then
    needs_install=1
    log "OMV config DB certificate differs from staged (or unreadable)"
fi

served_fp() {
    echo | openssl s_client -connect "127.0.0.1:$1" -servername "$TS_HOSTNAME" 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}
if [ "$(served_fp 9000)" != "$STAGED_FP" ]; then
    needs_restart_minio=1
else
    needs_restart_minio=0
fi

if [ "$needs_install" -eq 0 ] && [ "$needs_restart_minio" -eq 0 ]; then
    log "certificate unchanged and fully installed (expires $(openssl x509 -in "$PRIMARY_CRT" -noout -enddate | cut -d= -f2)); nothing to do"
    exit 0
fi

# ---------------------------------------------------------------------------
# 3. Install primary copy (OMV/nginx reference these) and the MinIO copy.
#    The MinIO container runs as uid 994 (user 's3'), gid 100 (users).
#    The CAs/ directory must exist and be writable: MinIO creates it at
#    startup and exits if it cannot.
# ---------------------------------------------------------------------------
install -d -m 750 -o 994 -g 100 "$MINIO_CERT_DIR"
install -d -m 750 -o 994 -g 100 "${MINIO_CERT_DIR}/CAs"

if [ "$needs_install" -eq 1 ]; then
    log "installing new certificate"
    install -m 644 "${STAGING_DIR}/server.crt" "$PRIMARY_CRT"
    install -m 600 "${STAGING_DIR}/server.key" "$PRIMARY_KEY"

    install -m 440 -o 994 -g 100 "${STAGING_DIR}/server.crt" "${MINIO_CERT_DIR}/public.crt"
    install -m 400 -o 994 -g 100 "${STAGING_DIR}/server.key" "${MINIO_CERT_DIR}/private.key"

    # -----------------------------------------------------------------------
    # 4. Update the OMV certificate object in the config DB (same UUID, so
    #    nginx's existing ssl_certificate references stay valid), then run
    #    the targeted salt deploy that renders the files and reloads nginx.
    # -----------------------------------------------------------------------
    python3 - "$PRIMARY_CRT" "$PRIMARY_KEY" "$CERT_COMMENT" "$OMV_CERT_MODEL" <<'PY' | omv-confdbadm update "$OMV_CERT_MODEL" -
import json
import subprocess
import sys

crt_path, key_path, comment, model = sys.argv[1:5]
with open(crt_path) as f:
    crt = f.read()
with open(key_path) as f:
    key = f.read()

objs = json.loads(subprocess.check_output(["omv-confdbadm", "read", model]))
if not objs:
    sys.exit("no certificate object found in OMV config DB; refusing to create one blindly")
obj = objs[0]
obj["certificate"] = crt
obj["privatekey"] = key
obj["comment"] = comment
json.dump(obj, sys.stdout)
PY
    log "OMV certificate object updated (uuid preserved)"

    omv-salt deploy run certificates nginx >/dev/null
    log "salt deployed certificates + nginx (graceful reload)"
fi

# ---------------------------------------------------------------------------
# 5. Restart MinIO only when it is not already serving the staged
#    certificate (covers a just-patched unit, a renewal, or a stale
#    container) — avoids a weekly restart blip.
# ---------------------------------------------------------------------------
if [ "$needs_restart_minio" -eq 1 ]; then
    if systemctl is-active --quiet "$MINIO_UNIT"; then
        systemctl restart "$MINIO_UNIT"
        log "minio restarted to pick up the certificate"
    else
        log "minio is not running; it will pick up the certificate on next start"
    fi
fi

# ---------------------------------------------------------------------------
# 6. Post-change verification. A failure here fails the unit so it is
#    visible, rather than silently serving a stale certificate.
# ---------------------------------------------------------------------------
for port in 443 9000 9001; do
    echo | openssl s_client -connect "127.0.0.1:${port}" -servername "$TS_HOSTNAME" 2>/dev/null \
        | openssl x509 -noout -checkend $((MIN_DAYS_REMAINING * 86400)) \
        || die "port ${port} is not serving a valid certificate"
done
log "verified TLS on :443, :9000, :9001"
log "renewal complete"
