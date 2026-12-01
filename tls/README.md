# TLS for nas.story-beta.ts.net (OMV Web UI + MinIO)

End-to-end TLS for the NAS using Let's Encrypt certificates issued through
Tailscale's built-in certificate authority integration, served for:

| Service | Endpoint | TLS terminator |
|---|---|---|
| OMV web UI | `https://nas.story-beta.ts.net/` (nginx `:443`) | nginx (OMV-managed) |
| MinIO S3 API | `https://nas.story-beta.ts.net:9000` | MinIO (`--certs-dir`) |
| MinIO console | `https://nas.story-beta.ts.net:9001` | MinIO (`--certs-dir`) |

## How it works

```
systemd timer (weekly, randomized)
  └─ tls-cert-renew.sh
       ├─ single-flight: flock /run/tls-cert-renew.lock (overlapping run exits 0)
       ├─ wait for real tailnet connectivity: BackendState=Running (≤24×5s)
       ├─ tailscale cert nas.story-beta.ts.net --min-validity=720h   (timeout 300s)
       │    (requests ≥ RENEW_AT_DAYS=30 of remaining validity, so a cached cert
       │     ageing past 30 days forces a fresh issuance; 90-day LE certs — the
       │     renewal window is pinned by the script, not daemon internals)
       │    └─ sanity: SAN must include the hostname, ≥14 days remaining (MIN_DAYS_REMAINING)
       ├─ progress check (every run, before the no-op exit): if the staged cert is
       │    unchanged from the last recorded fingerprint (/var/lib/tls-renew/last-fp)
       │    AND has <30 days left, fail loudly — tailscale returned the cached cert
       │    despite the --min-validity request, so the issuance path may be broken
       │    (tailnet HTTPS disabled, ACL/account change) and a no-op would be a lie
       ├─ if any end-state is stale (files, OMV DB, salt-rendered nginx cert, :443/:9000 served certs):
       │    ├─ install /etc/tailscale-certs/nas.story-beta.ts.net.{crt,key}      (root:root, key 0600)
       │    ├─ install /etc/tailscale-certs/minio/{public.crt,private.key}       (s3:users, key 0400)
       │    ├─ update OMV config DB object conf.system.certificate.ssl (in place, same UUID)
       │    ├─ omv-salt deploy run certificates nginx   (renders cert files)
       │    ├─ systemctl reload nginx                   (explicit, only if :443 still serves a stale cert)
       │    └─ systemctl restart container-minio-app    (~5s, only if :9000 serves a stale cert)
       └─ verify: served certs on :443/:9000/:9001 must match the staged fingerprint (identity, not just expiry)
```

Design notes:

- **Single hostname, single cert**: `nas.story-beta.ts.net` only. Historic
  domains (`nas.thebutlers.me`) are intentionally not served.
- **OMV integration is via the config DB**, not by hand-editing salt-rendered
  files, so OMV's own config management stays consistent across upgrades and
  GUI "apply" operations. The existing certificate object (UUID
  `f010e2b6-b710-424c-9e68-350a878eedd4`) is updated in place so nginx's
  existing `ssl_certificate` references remain valid.
- **No secrets in this repository.** The MinIO systemd unit (which contains
  credentials) is patched in place on the NAS by `deploy.sh`; only the patch
  logic lives here.
- **Failure visibility**: the renewal runs as a oneshot systemd service; any
  failure marks the unit failed (journald/systemd-visible) and triggers the
  `OnFailure=` alert chain — see "Failure visibility / alerting" below.
- **Pinned renewal window, two thresholds**: `tailscale cert` is invoked
  with `--min-validity 720h` (`RENEW_AT_DAYS=30`), so the daemon must
  return a certificate with at least 30 days of life instead of any
  unexpired cached cert — the renewal window is defined by this script,
  not undocumented daemon internals. `MIN_DAYS_REMAINING=14` is the
  separate refuse-to-install floor: a staged cert with less than 14 days
  remaining is never installed. With a weekly timer that leaves one
  attempt of margin between the two.
- **Broken-issuance detection (progress check)**: the script records the
  staged certificate's fingerprint in `/var/lib/tls-renew/last-fp` and,
  on every run (including no-ops, before the no-op exit), compares it
  with the staged cert's days-remaining. If the fingerprint is unchanged
  *and* fewer than `RENEW_AT_DAYS` remain, `tailscale cert` returned the
  cached cert despite the validity request — the issuance path may be
  broken (tailnet HTTPS disabled, ACL or account change) — and the run
  fails instead of reporting a healthy no-op for weeks. The first run on
  a host (no state file) only records the fingerprint. Days-remaining is
  logged on every run, so `journalctl -u tailscale-cert-renew.service` is
  a usable timeline of the renewal window.
- **Bounded runtime — no infinite hangs**: every external call is wrapped
  in `timeout(1)` (`tailscale cert` at 300s, each `openssl s_client` probe
  at 30s, the readiness poll at 10s), and the unit sets
  `TimeoutStartSec=600`. Previously the oneshot had no timeout, so a
  wedged `tailscale cert` or half-open TLS listener left the unit active
  forever — and while active, systemd will not start a second instance,
  so every subsequent timer firing was a no-op and the certificate
  silently aged out. A `tailscale cert` timeout is reported distinctly
  (exit 124) in the failure message.
- **Single-flight lock**: the script opens
  `/run/tls-cert-renew.lock` and takes a non-blocking `flock` before doing
  anything. A manual `systemctl start tailscale-cert-renew.service` that
  overlaps a timer firing loses the race and exits 0 — a concurrent
  healthy run is not a failure, so no alert fires.
- **Readiness gate + hourly retry**: `tailscale status --peers=false`
  only proves the daemon answers (it returns 0 in `Starting`/
  `NeedsLogin`), and `After=tailscaled.service` orders against process
  start, not tailnet connectivity. The script instead waits (up to
  24 × 5s) for `BackendState: Running` via `tailscale status --json`
  before touching anything, and dies with a clear message if the tailnet
  never connects. The unit also carries `Restart=on-failure` /
  `RestartSec=1h` / `StartLimitIntervalSec=0`, so a failed weekly attempt
  (e.g. the `Persistent=true` boot catch-up racing a not-yet-connected
  tailnet) retries hourly instead of waiting a week.
- **Unit hardening**: the renewal unit (a root oneshot that handles
  private keys) sets `NoNewPrivileges=`, `PrivateTmp=`, `ProtectHome=`,
  `RestrictSUIDSGID=`, `UMask=0077` and `MemoryMax=512M`. Stronger
  sandboxing (`ProtectSystem` etc.) is deliberately not used — the
  script writes `/etc` and `/var/lib` and calls `systemctl`/`omv-salt`.
- **Identity-based verification**: the renewal script's no-op decision and
  its final verification compare the SHA-256 fingerprint *served* on
  `:443`/`:9000`/`:9001` (plus the salt-rendered nginx cert file and the
  MinIO cert files) against the staged certificate, so a failed salt deploy
  or a missed nginx reload can never settle into a silent
  "unchanged and fully installed" state. Because salt only reloads nginx
  when its rendered files change, the script reloads nginx explicitly when
  `:443` still serves a stale certificate, and dies (failing the unit) if
  the reload does not take effect.

## Prerequisites

- Tailnet must have HTTPS certificates enabled
  (Tailscale admin console → DNS → HTTPS certificates). `tailscale cert` fails
  with a clear error if not.
- MagicDNS enabled (already true for this tailnet).
- OMV 8 with `omv-confdbadm` / `omv-salt` available.
- The MinIO pod running via the standalone `container-minio-app.service`
  unit (unmanaged by OMV since the OMV 8 migration).

## Deploy

Run on the NAS as root from a checkout of this directory:

```bash
./deploy.sh
```

Idempotent: safe to re-run. See `deploy.sh --help`-style header for
environment overrides (`TS_HOSTNAME`).

## Renewal

Automatic. Check status with:

```bash
systemctl list-timers tailscale-cert-renew.timer
journalctl -u tailscale-cert-renew.service
```

Manual run (safe; no-ops unless the cert is due):

```bash
systemctl start tailscale-cert-renew.service
```

## Failure visibility / alerting

A renewal failure is pushed to the operator, not only pullable from
`systemctl`/`journald`:

- **OnFailure chain**: `tailscale-cert-renew.service` carries
  `OnFailure=tls-cert-alert@%n.service`, which starts the
  `tls-cert-alert@.service` template with the failed unit's name as the
  instance.
- **Alert script**: the template runs `/usr/local/sbin/tls-cert-alert.sh
  <unit>` (installed by `deploy.sh`, mode 700). Every action is
  failure-tolerant and the script always exits 0, so the alert can never
  itself fail the chain. Actions, in order:
  1. `logger -p daemon.error -t tls-alert` → journald, the always-present
     channel: `journalctl -t tls-alert`
  2. writes the marker file `/var/lib/tls-renew/FAILED` containing the
     failed unit name and date — greppable (`test -e
     /var/lib/tls-renew/FAILED`) and survives reboots; cleared only by a
     successful `deploy.sh` run, never by a renewal
  3. `wall`s a one-line broadcast to logged-in consoles
  4. optionally POSTs a short JSON message to a webhook when
     `/etc/default/tls-cert-alert` defines `TLS_ALERT_WEBHOOK_URL`
     (non-empty) and curl is installed — e.g. an ntfy.sh-style endpoint.
     This is an operator-side extension point; no URL or secret is stored
     in this repository. Skipped silently when unconfigured.
- **monit check**: `monit-tls-cert.conf` (installed to
  `/etc/monit/conf.d/tls-cert.conf`) runs the end-to-end verifier every
  2 cycles and alerts on non-zero status:
  `check program tls-cert-verify with path "/usr/local/sbin/tls-cert-verify"`.

To test the OnFailure chain on the NAS:

```bash
systemctl start tls-cert-alert@tailscale-cert-renew.service
```

then check `journalctl -t tls-alert`, `/var/lib/tls-renew/FAILED` and the
wall output, and remove the marker afterwards (`rm
/var/lib/tls-renew/FAILED`) or re-run `deploy.sh`.

**Mail delivery is currently broken on this host**: the postfix relay
credential (SendGrid) is dead, so OMV's and monit's mail alerts do not
arrive. The operator must fix the relay for mail delivery; journald, the
marker file and `wall` work regardless.

## Verification

`deploy.sh` installs the verifier to `/usr/local/sbin/tls-cert-verify`
(mode 700) and runs it as its final deployment step. Re-run it any time
on the NAS:

```bash
/usr/local/sbin/tls-cert-verify
```

Checks (exit code 0 = all passed):

- certificate files exist with sane permissions; the permission logic is
  octal-aware (a MinIO key with mode 0444 is correctly rejected as
  world-readable, not mistaken for 444 < 644)
- the served certificates on `:443`, `:9000`, `:9001` match the installed
  certificate's SHA-256 fingerprint — identity, not just expiry — so a
  stale-cert-forever state (e.g. a missed nginx reload or salt deploy)
  is caught; they must also cover `nas.story-beta.ts.net`, be issued by
  Let's Encrypt, and have ≥21 days remaining
- nginx's actual credential files: the salt-rendered certificate named by
  `ssl_certificate` in `/etc/nginx/sites-enabled/openmediavault-webgui`
  matches the installed certificate, its key is root-only (no group or
  world access), and the key↔certificate pairs match (public-key
  comparison) for both nginx and MinIO
- the MinIO unit (`/etc/systemd/system/container-minio-app.service`)
  still carries `--certs-dir /certs` and the certs volume
- the OMV config DB object matches the installed certificate
- the renewal timer is active **and** enabled; the renewal service is not
  in a failed state and its last result is `success`
- service health endpoints respond over HTTPS

## Rollback

1. Stop the timer: `systemctl disable --now tailscale-cert-renew.timer`
2. Restore OMV config DB from the pre-deploy backup:
   `cp /root/config.xml.pre-tls-YYYYMMDD /etc/openmediavault/config.xml`
   followed by `omv-salt deploy run certificates nginx`
3. Revert the MinIO unit: remove the `-v .../certs` volume and
   `--certs-dir /certs` arguments, `systemctl daemon-reload && systemctl
   restart container-minio-app.service`
4. Remove the failure alerting: `rm /etc/systemd/system/tls-cert-alert@.service
   /usr/local/sbin/tls-cert-alert.sh /etc/monit/conf.d/tls-cert.conf
   /var/lib/tls-renew/FAILED` followed by `systemctl daemon-reload &&
   systemctl reload monit`
