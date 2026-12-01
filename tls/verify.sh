#!/usr/bin/env bash
# verify.sh — end-to-end verification of TLS for nas.story-beta.ts.net.
#
# Checks:
#   - certificate files exist with sane ownership/permissions
#   - nginx (:443), MinIO (:9000) and MinIO console (:9001) serve a
#     certificate for nas.story-beta.ts.net, issued by Let's Encrypt,
#     with at least MIN_DAYS_REMAINING days left
#   - the OMV config DB object matches the installed certificate
#   - the renewal timer is active
#   - service health endpoints respond over HTTPS
#
# Exit code 0 = all checks passed.
set -euo pipefail

TS_HOSTNAME="${TS_HOSTNAME:-nas.story-beta.ts.net}"
CERT_ROOT="/etc/tailscale-certs"
PRIMARY_CRT="${CERT_ROOT}/${TS_HOSTNAME}.crt"
PRIMARY_KEY="${CERT_ROOT}/${TS_HOSTNAME}.key"
MINIO_CERT_DIR="${CERT_ROOT}/minio"
MIN_DAYS_REMAINING=21
FAILURES=0

ok()   { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
note() { printf '  ----  %s\n' "$*"; }

check() { # check <description> <command...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}

echo "== certificate files =="
for f in "$PRIMARY_CRT" "$PRIMARY_KEY" "${MINIO_CERT_DIR}/public.crt" "${MINIO_CERT_DIR}/private.key"; do
    check "$f exists" test -f "$f"
done
key_perms=$(stat -c '%a' "$PRIMARY_KEY" 2>/dev/null || echo missing)
check "primary key is root-only (${key_perms})" test "$key_perms" = "600"
minio_key_perms=$(stat -c '%a' "${MINIO_CERT_DIR}/private.key" 2>/dev/null || echo missing)
check "minio key is not world-readable (${minio_key_perms})" test "$minio_key_perms" != "missing" -a "$minio_key_perms" -lt "644"

echo "== served certificates (issuer, hostname, expiry) =="
for port in 443 9000 9001; do
    served=$(echo | openssl s_client -connect "127.0.0.1:${port}" -servername "$TS_HOSTNAME" 2>/dev/null | openssl x509 -noout -subject -issuer -enddate -checkend $((MIN_DAYS_REMAINING * 86400)) 2>/dev/null) || served=""
    if [ -z "$served" ]; then
        fail ":${port} does not serve a certificate"
        continue
    fi
    if printf '%s' "$served" | grep -q "CN *= *${TS_HOSTNAME}"; then ok ":${port} serves ${TS_HOSTNAME}"; else fail ":${port} hostname mismatch: $(printf '%s' "$served" | head -1)"; fi
    if printf '%s' "$served" | grep -q "Let's Encrypt"; then ok ":${port} issuer is Let's Encrypt"; else fail ":${port} unexpected issuer"; fi
    if printf '%s' "$served" | grep -q "will not expire"; then ok ":${port} >${MIN_DAYS_REMAINING} days remaining"; else fail ":${port} expires within ${MIN_DAYS_REMAINING} days"; fi
    note "$(printf '%s' "$served" | grep -o 'notAfter=.*' || true)"
done

echo "== OMV config DB consistency =="
if command -v omv-confdbadm >/dev/null 2>&1; then
    if omv-confdbadm read conf.system.certificate.ssl 2>/dev/null | python3 -c "
import json, sys
obj = json.load(sys.stdin)[0]
with open('${PRIMARY_CRT}') as f:
    disk = f.read()
sys.exit(0 if obj['certificate'].strip() in disk or disk.strip() in obj['certificate'].strip() else 1)
"; then ok "OMV DB object matches installed certificate"; else fail "OMV DB object differs from installed certificate"; fi
else
    note "omv-confdbadm unavailable; skipping"
fi

echo "== renewal automation =="
check "tailscale-cert-renew.timer is active" systemctl is-active tailscale-cert-renew.timer
check "renewal script is installed" test -x /usr/local/sbin/tls-cert-renew.sh

echo "== health endpoints over HTTPS =="
check "OMV web UI responds (HTTP 200/302)" sh -c "curl -s -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}/ | grep -qE '^(200|302)$'"
check "MinIO API health" sh -c "curl -s -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}:9000/minio/health/live | grep -q '^200$'"
check "MinIO console responds" sh -c "curl -sk -o /dev/null -w '%{http_code}' https://${TS_HOSTNAME}:9001/ | grep -qE '^(200|302)$'"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
    exit 0
fi
echo "${FAILURES} CHECK(S) FAILED"
exit 1
