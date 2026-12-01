#!/usr/bin/env bash
# verify.sh — end-to-end verification of TLS for nas.story-beta.ts.net.
#
# Checks:
#   - certificate files exist with sane ownership/permissions (octal-aware)
#   - the installed certificate is parseable (identity baseline)
#   - nginx's actual credential files: the salt-rendered certificate named
#     by ssl_certificate in /etc/nginx/sites-enabled/openmediavault-webgui
#     matches the installed certificate, its key is root-only, and the
#     nginx and MinIO key/certificate pairs match
#   - the MinIO unit still carries --certs-dir /certs and the read-only
#     certs volume (-v .../certs:ro), the certs dir is NOT owned by the
#     MinIO user (defense-in-depth check for the directory-ownership
#     half of that hardening, finding #9), and the self-heal patcher
#     that re-applies the unit arguments is installed
#   - nginx (:443), MinIO (:9000) and MinIO console (:9001) serve the
#     installed certificate (identity, not just expiry), for
#     nas.story-beta.ts.net, issued by Let's Encrypt, with at least
#     MIN_DAYS_REMAINING days left
#   - the OMV config DB object matches the installed certificate; the
#     object is selected by the uuid nginx references (never
#     positionally), and an empty DB certificate field counts as
#     differing, not as a trivial match
#   - the renewal timer is active and enabled; the renewal service is not
#     failed and its last result is success
#   - service health endpoints respond over HTTPS, and the web UI's
#     plain :80 listener redirects to https (301/308) instead of
#     serving the UI in cleartext (finding #13)
#
# Exit code 0 = all checks passed.
#
# Installed by deploy.sh to /usr/local/sbin/tls-cert-verify.
set -euo pipefail

TS_HOSTNAME="${TS_HOSTNAME:-nas.story-beta.ts.net}"
CERT_ROOT="/etc/tailscale-certs"
PRIMARY_CRT="${CERT_ROOT}/${TS_HOSTNAME}.crt"
PRIMARY_KEY="${CERT_ROOT}/${TS_HOSTNAME}.key"
MINIO_CERT_DIR="${CERT_ROOT}/minio"
MINIO_UNIT="/etc/systemd/system/container-minio-app.service"
NGINX_SITE_CONF="/etc/nginx/sites-enabled/openmediavault-webgui"
RENEW_UNIT="tailscale-cert-renew.service"
MIN_DAYS_REMAINING=21
FAILURES=0

ok()   { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
note() { printf '  ----  %s\n' "$*"; }

check() { # check <description> <command...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}

fingerprint() { # fingerprint <certificate file> — SHA-256, empty on failure
    openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}

pair_matches() { # pair_matches <certificate> <private key>
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$1" -noout -pubkey 2>/dev/null || true)"
    key_pub="$(openssl pkey -in "$2" -pubout 2>/dev/null || true)"
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

fetch_cert_pem() { # fetch_cert_pem <port> — collection only, no judgement
    echo | openssl s_client -connect "127.0.0.1:$1" -servername "$TS_HOSTNAME" 2>/dev/null \
        | awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' || true
}

echo "== certificate files =="
for f in "$PRIMARY_CRT" "$PRIMARY_KEY" "${MINIO_CERT_DIR}/public.crt" "${MINIO_CERT_DIR}/private.key"; do
    check "$f exists" test -f "$f"
done
key_perms=$(stat -c '%a' "$PRIMARY_KEY" 2>/dev/null || echo missing)
check "primary key is root-only, mode 0600 (${key_perms})" test "$key_perms" = "600"
minio_key_perms=$(stat -c '%a' "${MINIO_CERT_DIR}/private.key" 2>/dev/null || echo missing)
if [ "$minio_key_perms" = "missing" ]; then
    fail "minio key is not world-readable (file missing)"
elif (( 8#$minio_key_perms & 0004 )); then
    fail "minio key is world-readable (${minio_key_perms})"
else
    ok "minio key is not world-readable (${minio_key_perms})"
fi

echo "== installed certificate (identity baseline) =="
installed_fp="$(fingerprint "$PRIMARY_CRT" || true)"
if [ -n "$installed_fp" ]; then
    ok "installed certificate is parseable (${installed_fp})"
else
    fail "installed certificate is missing or unparseable (${PRIMARY_CRT})"
fi

echo "== nginx credential files =="
# nginx does not read $PRIMARY_CRT; it reads the file salt renders from the
# OMV config DB (/etc/ssl/certs/openmediavault-<uuid>.crt) and its key.
salt_crt="$(awk '$1 == "ssl_certificate" {print $2; exit}' "$NGINX_SITE_CONF" 2>/dev/null | tr -d ';' || true)"
salt_key="$(awk '$1 == "ssl_certificate_key" {print $2; exit}' "$NGINX_SITE_CONF" 2>/dev/null | tr -d ';' || true)"
# The OMV config DB object is identified by the uuid nginx references (the
# salt-rendered filename is /etc/ssl/certs/openmediavault-<uuid>.crt). The
# DB-consistency check below selects the object by this uuid — never
# positionally — so it can never compare against the wrong object if a
# second certificate ever exists in the DB.
OMV_CERT_UUID=""
if [ -n "$salt_crt" ]; then
    OMV_CERT_UUID="$(basename "$salt_crt")"
    OMV_CERT_UUID="${OMV_CERT_UUID%.crt}"
    OMV_CERT_UUID="${OMV_CERT_UUID#openmediavault-}"
fi
if [ -z "$salt_crt" ]; then
    fail "nginx site config names no ssl_certificate (${NGINX_SITE_CONF})"
else
    if [ -f "$salt_crt" ]; then
        ok "nginx certificate file exists (${salt_crt})"
        if [ -z "$installed_fp" ]; then
            note "nginx certificate identity check skipped (installed certificate unreadable)"
        elif [ "$(fingerprint "$salt_crt")" = "$installed_fp" ]; then
            ok "nginx certificate file matches the installed certificate"
        else
            fail "nginx certificate file differs from the installed certificate (${salt_crt})"
        fi
    else
        fail "nginx certificate file missing (${salt_crt})"
    fi
fi
if [ -z "$salt_key" ]; then
    fail "nginx site config names no ssl_certificate_key (${NGINX_SITE_CONF})"
else
    if [ -f "$salt_key" ]; then
        ok "nginx key file exists (${salt_key})"
        nginx_key_perms="$(stat -c '%a' "$salt_key" 2>/dev/null || echo missing)"
        nginx_key_group="$(stat -c '%G' "$salt_key" 2>/dev/null || echo unknown)"
        if [ "$nginx_key_perms" = "missing" ]; then
            fail "nginx key is root-only (file missing)"
        elif (( 8#$nginx_key_perms & 0004 )); then
            fail "nginx key is world-readable (${nginx_key_perms})"
        elif (( 8#$nginx_key_perms & 0040 )) && [ "$nginx_key_group" != "root" ]; then
            fail "nginx key is group-readable by ${nginx_key_group} (${nginx_key_perms})"
        else
            ok "nginx key access is restricted (${nginx_key_perms} root:${nginx_key_group})"
        fi
    else
        fail "nginx key file missing (${salt_key})"
    fi
fi
if [ -n "$salt_crt" ] && [ -f "$salt_crt" ] && [ -n "$salt_key" ] && [ -f "$salt_key" ]; then
    if pair_matches "$salt_crt" "$salt_key"; then
        ok "nginx key matches the nginx certificate"
    else
        fail "nginx key does not match the nginx certificate"
    fi
else
    note "nginx key/certificate pair check skipped (files missing above)"
fi

echo "== minio certificate and unit =="
if [ -f "${MINIO_CERT_DIR}/public.crt" ] && [ -f "${MINIO_CERT_DIR}/private.key" ]; then
    if pair_matches "${MINIO_CERT_DIR}/public.crt" "${MINIO_CERT_DIR}/private.key"; then
        ok "minio key matches the minio certificate"
    else
        fail "minio key does not match the minio certificate"
    fi
else
    note "minio key/certificate pair check skipped (files missing above)"
fi
if [ -f "$MINIO_UNIT" ]; then
    if grep -qF -- "--certs-dir /certs" "$MINIO_UNIT"; then
        ok "minio unit passes --certs-dir /certs"
    else
        fail "minio unit is missing --certs-dir /certs (${MINIO_UNIT})"
    fi
    if grep -qF -- "-v ${MINIO_CERT_DIR}:/certs:ro" "$MINIO_UNIT"; then
        ok "minio unit mounts ${MINIO_CERT_DIR} at /certs read-only (:ro)"
    else
        fail "minio unit is missing the read-only certs volume (-v ${MINIO_CERT_DIR}:/certs:ro)"
    fi
else
    fail "minio unit not found (${MINIO_UNIT})"
fi
# Defense in depth for finding #9: the certs dir must not be owned by
# the MinIO user — anything running as that uid (the internet-adjacent
# S3 server) must not be able to replace its own served certificate or
# write arbitrary files into the directory.
minio_uid="$(id -u s3 2>/dev/null || true)"
certs_dir_uid="$(stat -c '%u' "$MINIO_CERT_DIR" 2>/dev/null || true)"
if [ -z "$certs_dir_uid" ]; then
    fail "minio certs dir is missing for the ownership check (${MINIO_CERT_DIR})"
elif [ -z "$minio_uid" ]; then
    fail "cannot resolve the MinIO user ('s3') for the certs dir ownership check"
elif [ "$certs_dir_uid" = "$minio_uid" ]; then
    fail "minio certs dir is owned by the MinIO user (uid ${minio_uid}); it must be root-owned (finding #9)"
else
    ok "minio certs dir is not owned by the MinIO user (uid ${certs_dir_uid})"
fi

echo "== served certificates (identity, issuer, hostname, expiry) =="
for port in 443 9000 9001; do
    # Collection only: fetch the certificate once, then judge. -checkend
    # exits 1 for a near-expiry certificate; running it in the same
    # pipeline as the text extraction would make a near-expiry certificate
    # look like "no certificate served", so it is kept separate.
    pem="$(fetch_cert_pem "$port")"
    if [ -z "$pem" ]; then
        fail ":${port} does not serve a certificate"
        continue
    fi
    served="$(printf '%s' "$pem" | openssl x509 -noout -subject -issuer -enddate 2>/dev/null || true)"
    if [ -z "$served" ]; then
        fail ":${port} serves an unparseable certificate"
        continue
    fi
    if printf '%s' "$served" | grep -q "CN *= *${TS_HOSTNAME}"; then ok ":${port} serves ${TS_HOSTNAME}"; else fail ":${port} hostname mismatch: $(printf '%s' "$served" | head -1)"; fi
    if printf '%s' "$served" | grep -q "Let's Encrypt"; then ok ":${port} issuer is Let's Encrypt"; else fail ":${port} unexpected issuer"; fi
    if printf '%s' "$pem" | openssl x509 -noout -checkend $((MIN_DAYS_REMAINING * 86400)) >/dev/null 2>&1; then
        ok ":${port} >${MIN_DAYS_REMAINING} days remaining"
    else
        fail ":${port} expires within ${MIN_DAYS_REMAINING} days"
    fi
    fp="$(printf '%s' "$pem" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true)"
    if [ -z "$installed_fp" ]; then
        note ":${port} identity check skipped (installed certificate unreadable)"
    elif [ "$fp" = "$installed_fp" ]; then
        ok ":${port} serves the installed certificate"
    else
        fail ":${port} is not serving the installed certificate (identity mismatch)"
    fi
    note "$(printf '%s' "$served" | grep -o 'notAfter=.*' || true)"
done

echo "== OMV config DB consistency =="
if command -v omv-confdbadm >/dev/null 2>&1; then
    if [ -z "$OMV_CERT_UUID" ]; then
        fail "cannot determine the OMV certificate uuid nginx references (no ssl_certificate parsed above)"
    elif omv-confdbadm read conf.system.certificate.ssl 2>/dev/null | python3 -c "
import json, sys
want_uuid, crt_path = sys.argv[1], sys.argv[2]
objs = json.load(sys.stdin)
obj = next((o for o in objs if o.get('uuid') == want_uuid), None)
if obj is None:
    sys.exit(1)
db_cert = (obj.get('certificate') or '').strip()
# An empty DB certificate field must count as differing: '' in disk is
# true for any installed certificate, so a trivial match would mask a
# wiped DB field as consistent.
if not db_cert:
    sys.exit(1)
with open(crt_path) as f:
    disk = f.read()
sys.exit(0 if db_cert in disk or disk.strip() in db_cert else 1)
" "$OMV_CERT_UUID" "$PRIMARY_CRT"; then
        ok "OMV DB object (uuid ${OMV_CERT_UUID}) matches installed certificate"
    else
        fail "OMV DB object differs from installed certificate (uuid ${OMV_CERT_UUID})"
    fi
else
    note "omv-confdbadm unavailable; skipping"
fi

echo "== renewal automation =="
check "tailscale-cert-renew.timer is active" systemctl is-active tailscale-cert-renew.timer
check "tailscale-cert-renew.timer is enabled" systemctl is-enabled tailscale-cert-renew.timer
if systemctl is-failed --quiet "$RENEW_UNIT" 2>/dev/null; then
    fail "${RENEW_UNIT} is in a failed state"
else
    ok "${RENEW_UNIT} is not failed"
fi
svc_result="$(systemctl show -p Result --value "$RENEW_UNIT" 2>/dev/null || echo unknown)"
case "$svc_result" in
    failed|exit-code|signal|core-dump|timeout|oom|start-limit-hit|unknown)
        fail "${RENEW_UNIT} last result is '${svc_result}'"
        ;;
    *)
        ok "${RENEW_UNIT} last result is not a failure (${svc_result:-unset})"
        ;;
esac
check "renewal script is installed" test -x /usr/local/sbin/tls-cert-renew.sh
check "minio unit patcher is installed" test -x /usr/local/sbin/tls-patch-minio-unit

echo "== health endpoints over HTTPS =="
check "OMV web UI responds (HTTP 200/302)" sh -c "curl -s -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}/ | grep -qE '^(200|302)$'"
# finding #13: the :80 listener must redirect, never serve a cleartext 200.
check "OMV web UI redirects plain HTTP to https (301/308)" sh -c "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/ | grep -qE '^(301|308)$'"
check "MinIO API health" sh -c "curl -s -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}:9000/minio/health/live | grep -q '^200$'"
check "MinIO console responds" sh -c "curl -sk -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}:9001/ | grep -qE '^(200|302)$'"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
    exit 0
fi
echo "${FAILURES} CHECK(S) FAILED"
exit 1
