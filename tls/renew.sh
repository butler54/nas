#!/usr/bin/env bash
# renew.sh — ensure the Tailscale-issued Let's Encrypt certificate for
# nas.story-beta.ts.net is installed and served by OMV (nginx) and MinIO.
#
# No-ops unless the certificate content actually changed. Installed by
# deploy.sh to /usr/local/sbin/tls-cert-renew.sh and invoked weekly by
# tailscale-cert-renew.timer.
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

# ---------------------------------------------------------------------------
# 2. Detect change. Nothing to do if the served cert is already current.
# ---------------------------------------------------------------------------
fingerprint() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

if [ -f "$PRIMARY_CRT" ] && [ "$(fingerprint "$PRIMARY_CRT")" = "$(fingerprint "${STAGING_DIR}/server.crt")" ]; then
    log "certificate unchanged (still $(openssl x509 -in "$PRIMARY_CRT" -noout -enddate | cut -d= -f2)); nothing to do"
    exit 0
fi
log "new certificate detected, installing"

# ---------------------------------------------------------------------------
# 3. Install primary copy (OMV/nginx reference these) and the MinIO copy.
#    The MinIO container runs as uid 994 (user 's3'), gid 100 (users).
# ---------------------------------------------------------------------------
install -m 644 "${STAGING_DIR}/server.crt" "$PRIMARY_CRT"
install -m 600 "${STAGING_DIR}/server.key" "$PRIMARY_KEY"

install -d -m 750 -o 994 -g 100 "$MINIO_CERT_DIR"
install -m 440 -o 994 -g 100 "${STAGING_DIR}/server.crt" "${MINIO_CERT_DIR}/public.crt"
install -m 400 -o 994 -g 100 "${STAGING_DIR}/server.key" "${MINIO_CERT_DIR}/private.key"

# ---------------------------------------------------------------------------
# 4. Update the OMV certificate object in the config DB (same UUID, so
#    nginx's existing ssl_certificate references stay valid), then run the
#    targeted salt deploy that renders the cert files and reloads nginx.
# ---------------------------------------------------------------------------
python3 - "$PRIMARY_CRT" "$PRIMARY_KEY" "$CERT_COMMENT" <<'PY' | omv-confdbadm update "$OMV_CERT_MODEL" -
import json
import subprocess
import sys

crt_path, key_path, comment = sys.argv[1:4]
with open(crt_path) as f:
    crt = f.read()
with open(key_path) as f:
    key = f.read()

objs = json.loads(
    subprocess.check_output(["omv-confdbadm", "read", "conf.service.certificate.ssl"])
)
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

# ---------------------------------------------------------------------------
# 5. Restart MinIO to pick up the new certificate (deterministic; ~5s blip
#    once per actual renewal). Kept as a restart rather than relying on
#    in-container hot reload of the 2022 MinIO release.
# ---------------------------------------------------------------------------
if systemctl is-active --quiet "$MINIO_UNIT"; then
    systemctl restart "$MINIO_UNIT"
    log "minio restarted with renewed certificate"
fi

# ---------------------------------------------------------------------------
# 6. Post-change verification. A failure here fails the unit so it is
#    visible, rather than silently serving a stale certificate.
# ---------------------------------------------------------------------------
for port in 443 9000 9001; do
    echo | openssl s_client -connect "127.0.0.1:${port}" -servername "$TS_HOSTNAME" 2>/dev/null \
        | openssl x509 -noout -subject -checkend $((MIN_DAYS_REMAINING * 86400)) \
        || die "port ${port} is not serving a valid certificate"
done
log "verified TLS on :443, :9000, :9001"
log "renewal complete"
