#!/usr/bin/env bash
# renew.sh — ensure the Tailscale-issued Let's Encrypt certificate for
# nas.story-beta.ts.net is installed and served by OMV (nginx) and MinIO.
#
# No-ops unless end-state actually differs from the staged certificate.
# Change detection is end-state based (files, OMV config DB, the
# salt-rendered cert nginx reads, and what nginx and MinIO are currently
# serving), so a partially-failed previous run self-heals on the next
# invocation. Final verification is identity-based (served fingerprints
# must equal the staged fingerprint), not just expiry-based. Renewal
# timing is pinned via `tailscale cert --min-validity`, and an unchanged
# cert ageing inside the renewal window fails the run (broken-issuance
# detector) instead of passing as a healthy no-op. The script is
# single-flight (flock on /run/tls-cert-renew.lock; an overlapping run
# exits 0), waits for real tailnet connectivity before doing anything,
# and bounds every external call with `timeout(1)` so nothing can hang
# the oneshot unit forever. It also re-applies the MinIO unit TLS patch
# (idempotent, via tls-patch-minio-unit) before fetching the
# certificate, so a unit regenerated without its TLS arguments is
# repaired instead of leaving a permanently failing renewal and an
# HTTP-only MinIO.
#
# Installed by deploy.sh to /usr/local/sbin/tls-cert-renew.sh and invoked
# weekly by tailscale-cert-renew.timer.
#
# Exit codes: 0 = success (renewed, no change, or another run is active),
# 1 = failure (unit fails, visible via systemctl/journald).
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
UNIT_PATCHER="/usr/local/sbin/tls-patch-minio-unit"
STATE_DIR="/var/lib/tls-renew"
LAST_FP_FILE="${STATE_DIR}/last-fp"
# Renewal window: ask tailscale for at least this much remaining validity
# on every run (--min-validity), so renewal is forced inside the window
# instead of depending on undocumented daemon-side cache behaviour.
RENEW_AT_DAYS=30
# Refuse-to-install floor: a staged certificate with less remaining life
# than this is never installed. Distinct from RENEW_AT_DAYS: that is what
# we *request* from tailscale; this is the hard safety margin below which
# we do not trust the cert at all.
MIN_DAYS_REMAINING=14

log() { printf '[tls-renew] %s\n' "$*"; }
die() { printf '[tls-renew] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

# Single-flight lock: a manual `systemctl start tailscale-cert-renew.service`
# can overlap a timer firing, and both would write the staging files
# concurrently. The loser exits 0 — a concurrent healthy run is not a
# failure, so no alert fires and systemd's Restart logic stays quiet.
exec 9>/run/tls-cert-renew.lock
flock -n 9 || { log "another renewal run is active; exiting"; exit 0; }

fingerprint() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

# `tailscale status --peers=false` only proves the daemon answers — it
# returns 0 in Starting/NeedsLogin states, and After=tailscaled.service
# orders against process start, not tailnet connectivity. Wait for real
# connectivity instead: BackendState must be Running. Bounded so the
# Persistent=true boot catch-up run cannot hang here or race a
# not-yet-connected tailnet and burn the week's only attempt.
wait_for_tailnet() {
    local _
    for _ in $(seq 1 24); do
        if timeout 10 tailscale status --json 2>/dev/null \
                | grep -q '"BackendState": *"Running"'; then
            return 0
        fi
        sleep 5
    done
    return 1
}

# ---------------------------------------------------------------------------
# 1. Fetch the current certificate into staging. `--min-validity` pins the
#    renewal window: tailscale must return a certificate with at least
#    RENEW_AT_DAYS of remaining life, so a cached-but-ageing cert forces a
#    fresh issuance rather than relying on daemon-side cache defaults.
#    Weekly runs stay safe and within Let's Encrypt rate limits.
#    External calls are wrapped in `timeout` so a wedged tailscaled or a
#    half-open TLS listener cannot hang the run (and with it the oneshot
#    unit) forever.
# ---------------------------------------------------------------------------
wait_for_tailnet || die "tailscale never reached BackendState=Running within 120s; aborting without touching anything (is the tailnet connected?)"

# ---------------------------------------------------------------------------
# 1a. Self-heal the MinIO unit before any certificate work. If the unit
#     was ever regenerated without its TLS arguments (plugin reinstall,
#     restore from an OMV backup, a future OMV container manager), MinIO
#     comes back HTTP-only and the restart logic in step 6 could never
#     repair it — it would restart a plaintext MinIO and then die on the
#     identity check, leaving a permanently failing renewal and a
#     silently downgraded endpoint. Re-running the idempotent patcher
#     here converts that into a one-run self-heal. A missing patcher
#     means the deployment is incomplete — die, don't skip.
# ---------------------------------------------------------------------------
[ -x "$UNIT_PATCHER" ] || die "minio unit patcher missing: ${UNIT_PATCHER} (incomplete deployment? re-run deploy.sh)"
"$UNIT_PATCHER" || die "minio unit patcher failed (see message above)"

install -d -m 700 "$STAGING_DIR"
cert_status=0
timeout 300 tailscale cert --cert-file "${STAGING_DIR}/server.crt" \
                    --key-file "${STAGING_DIR}/server.key" \
                    --min-validity "$((RENEW_AT_DAYS * 24))h" \
                    "$TS_HOSTNAME" || cert_status=$?
if [ "$cert_status" -ne 0 ]; then
    if [ "$cert_status" -eq 124 ]; then
        die "tailscale cert timed out after 300s (wedged tailscaled?)"
    fi
    die "tailscale cert failed with status ${cert_status} (is HTTPS enabled for the tailnet?)"
fi

openssl x509 -in "${STAGING_DIR}/server.crt" -noout -checkend $((MIN_DAYS_REMAINING * 86400)) \
    || die "staged certificate expires within ${MIN_DAYS_REMAINING} days"

# Defense in depth: never install a certificate that is not actually for
# our hostname, whatever tailscale handed us.
san="$(openssl x509 -in "${STAGING_DIR}/server.crt" -noout -ext subjectAltName 2>/dev/null || true)"
printf '%s' "$san" | tr ',' '\n' | tr -d ' \t' | grep -qxF "DNS:${TS_HOSTNAME}" \
    || die "staged certificate does not cover ${TS_HOSTNAME} (subjectAltName mismatch)"

STAGED_FP="$(fingerprint "${STAGING_DIR}/server.crt")"
[ -n "$STAGED_FP" ] || die "could not fingerprint the staged certificate"

# Days remaining of the staged certificate — logged on every run so the
# journal is a usable timeline of the renewal window.
cert_end="$(openssl x509 -in "${STAGING_DIR}/server.crt" -noout -enddate | cut -d= -f2)"
cert_end_epoch="$(date -u -d "$cert_end" +%s)"
days_remaining=$(( (cert_end_epoch - "$(date -u +%s)") / 86400 ))
log "staged certificate has ${days_remaining} days remaining (expires ${cert_end})"

# ---------------------------------------------------------------------------
# 1b. Progress detection. We asked tailscale for at least RENEW_AT_DAYS of
#     validity, so an unchanged cert at full life is a legitimate no-op.
#     But if the staged fingerprint equals the last recorded one *and* the
#     cert has aged below RENEW_AT_DAYS, tailscale handed back the cached
#     cert despite our request — the issuance path may be broken (tailnet
#     HTTPS disabled, ACL or account change). Fail loudly instead of
#     reporting a healthy no-op for weeks. Runs before the no-op exit so
#     it fires on every invocation.
# ---------------------------------------------------------------------------
install -d -m 700 "$STATE_DIR"
LAST_FP=""
if [ -r "$LAST_FP_FILE" ]; then
    LAST_FP="$(cat "$LAST_FP_FILE")"
fi
if [ -n "$LAST_FP" ] && [ "$LAST_FP" = "$STAGED_FP" ] \
        && [ "$days_remaining" -lt "$RENEW_AT_DAYS" ]; then
    die "certificate not renewed and only ${days_remaining} days remain — issuance path may be broken"
fi
# First run (no state file yet): record the fingerprint, never die — there
# is no history to compare against.
printf '%s\n' "$STAGED_FP" >"$LAST_FP_FILE" || die "could not write state file ${LAST_FP_FILE}"

# ---------------------------------------------------------------------------
# 2. End-state change detection: staged certificate vs (a) installed files,
#    (b) OMV config DB, (c) the salt-rendered cert file nginx actually
#    reads, (d) the MinIO cert files, and what nginx (:443) and MinIO
#    (:9000) are currently serving.
# ---------------------------------------------------------------------------
needs_install=0
needs_restart_minio=0
needs_nginx_reload=0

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

# nginx does not read $PRIMARY_CRT; it reads the file salt renders from
# the OMV config DB (/etc/ssl/certs/openmediavault-<uuid>.crt). If that
# artifact is missing or stale, salt must re-render it.
NGINX_SITE_CONF="/etc/nginx/sites-enabled/openmediavault-webgui"
salt_crt="$(awk '$1 == "ssl_certificate" {print $2; exit}' "$NGINX_SITE_CONF" 2>/dev/null | tr -d ';')"
if [ -z "$salt_crt" ] || [ ! -f "$salt_crt" ] || [ "$(fingerprint "$salt_crt")" != "$STAGED_FP" ]; then
    needs_install=1
    log "salt-rendered nginx certificate differs from staged (or missing/unparseable)"
fi

if [ ! -f "${MINIO_CERT_DIR}/public.crt" ] || [ "$(fingerprint "${MINIO_CERT_DIR}/public.crt")" != "$STAGED_FP" ]; then
    needs_install=1
    log "minio certificate file differs from staged (or missing)"
fi

# Bounded probe: a half-open listener must not hang the run, so the
# s_client call is wrapped in `timeout 30`. On timeout the fingerprint
# comes back empty, which the callers treat as a mismatch (fail loudly).
served_fp() {
    echo | timeout 30 openssl s_client -connect "127.0.0.1:$1" -servername "$TS_HOSTNAME" 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}
if [ "$(served_fp 9000)" != "$STAGED_FP" ]; then
    needs_restart_minio=1
    log "minio is not serving the staged certificate on :9000"
fi
if [ "$(served_fp 443)" != "$STAGED_FP" ]; then
    needs_nginx_reload=1
    log "nginx is not serving the staged certificate on :443"
fi

if [ "$needs_install" -eq 0 ] && [ "$needs_restart_minio" -eq 0 ] && [ "$needs_nginx_reload" -eq 0 ]; then
    log "certificate unchanged and fully installed (${days_remaining} days remaining; expires ${cert_end}); nothing to do"
    exit 0
fi

# ---------------------------------------------------------------------------
# 3. Install primary copy (OMV/nginx reference these) and the MinIO copy.
#    The MinIO certs dir + CAs/ (owned by the 's3' user, uid/gid resolved
#    dynamically) were already created by the unit patcher in step 1a.
# ---------------------------------------------------------------------------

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
# 5. Explicit nginx reload when :443 still serves a stale certificate.
#    Salt only reloads nginx when its own rendered files changed, so an
#    unchanged-DB-but-stale-nginx (or a silently failed reload) state
#    must be repaired here rather than trusted.
# ---------------------------------------------------------------------------
if [ "$(served_fp 443)" != "$STAGED_FP" ]; then
    log "nginx on :443 is not serving the staged certificate; reloading nginx"
    nginx -t 2>&1 || die "nginx -t failed; refusing to reload"
    systemctl reload nginx || die "systemctl reload nginx failed"
    reloaded=0
    for _ in 1 2 3 4 5; do
        sleep 1
        if [ "$(served_fp 443)" = "$STAGED_FP" ]; then
            reloaded=1
            break
        fi
    done
    [ "$reloaded" -eq 1 ] || die "nginx still not serving the staged certificate on :443 after reload"
    log "nginx now serving the staged certificate on :443"
fi

# ---------------------------------------------------------------------------
# 6. Restart MinIO only when it is not already serving the staged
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
# 7. Post-change verification. Identity-based: each served certificate
#    must match the staged fingerprint, not merely be unexpired. A failure
#    here fails the unit so it is visible, rather than silently serving
#    a stale certificate.
# ---------------------------------------------------------------------------
for port in 443 9000 9001; do
    if [ "$(served_fp "$port")" != "$STAGED_FP" ]; then
        die "port ${port} is not serving the staged certificate (identity mismatch)"
    fi
    probe_status=0
    echo | timeout 30 openssl s_client -connect "127.0.0.1:${port}" -servername "$TS_HOSTNAME" 2>/dev/null \
        | openssl x509 -noout -checkend $((MIN_DAYS_REMAINING * 86400)) || probe_status=$?
    [ "$probe_status" -eq 0 ] || die "port ${port}: certificate check failed (status ${probe_status}; expiring within ${MIN_DAYS_REMAINING} days, or the TLS probe timed out)"
done
log "verified certificate identity and expiry on :443, :9000, :9001"
log "renewal complete"
