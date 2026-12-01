#!/usr/bin/env bash
# tls-cert-alert.sh — best-effort, dependency-free alert when a TLS
# certificate systemd unit fails.
#
# Invoked by the tls-cert-alert@.service template, which is triggered via
# OnFailure=tls-cert-alert@%n.service on tailscale-cert-renew.service (any
# other unit can adopt the same hook). The single argument is the name of
# the failed unit.
#
# Actions, in order, each failure-tolerant — the alert must never itself
# fail and mask the failure it reports:
#   1. logger → journald (the always-present channel)
#   2. marker file /var/lib/tls-renew/FAILED (greppable, survives reboots)
#   3. wall broadcast to logged-in consoles
#   4. optional webhook POST if /etc/default/tls-cert-alert defines
#      TLS_ALERT_WEBHOOK_URL (non-empty) and curl is installed; skipped
#      silently otherwise
#
# Idempotent: re-running just refreshes the marker. Always exits 0.
#
# Installed by deploy.sh to /usr/local/sbin/tls-cert-alert.sh (mode 700).
set -euo pipefail

FAILED_UNIT="${1:-unknown-unit}"
MARKER_DIR="/var/lib/tls-renew"
MARKER_FILE="${MARKER_DIR}/FAILED"
CONFIG_FILE="/etc/default/tls-cert-alert"
NOW="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date)"
MESSAGE="TLS renewal alert: ${FAILED_UNIT} failed at ${NOW}"

# 1. journald via syslog: always present on this host.
logger -p daemon.error -t tls-alert "$MESSAGE" || true

# 2. Marker file: the failure state is greppable and survives reboots.
#    Cleared only by a successful deploy.sh run, never by the renewal.
if install -d -m 700 "$MARKER_DIR" 2>/dev/null; then
    printf 'unit=%s\ndate=%s\n' "$FAILED_UNIT" "$NOW" >"$MARKER_FILE" 2>/dev/null || true
fi

# 3. wall: one-line broadcast to logged-in consoles.
printf '%s\n' "$MESSAGE" | wall 2>/dev/null || true

# 4. Optional webhook (e.g. an ntfy.sh-style endpoint). Configured on the
#    host via /etc/default/tls-cert-alert; no URL or secret lives in this
#    repository.
if [ -r "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE" || true
fi
WEBHOOK_URL="${TLS_ALERT_WEBHOOK_URL:-}"
if [ -n "$WEBHOOK_URL" ] && command -v curl >/dev/null 2>&1; then
    json_message="$(printf '%s' "$MESSAGE" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')" || json_message="$MESSAGE"
    curl -fsS --max-time 10 \
        -H 'Content-Type: application/json' \
        -d "{\"text\": \"${json_message}\"}" \
        "$WEBHOOK_URL" >/dev/null 2>&1 || true
fi

exit 0
