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
       ├─ tailscale cert nas.story-beta.ts.net   (no-op unless <30 days remain; 90-day LE certs)
       │    └─ sanity: SAN must include the hostname, ≥14 days remaining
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
  failure marks the unit failed and is journald-visible
  (`systemctl list-units --state=failed`).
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

## Verification

```bash
./verify.sh
```

Checks certificate files and permissions, the served certificate chain on
`:443`, `:9000`, `:9001` (hostname match, Let's Encrypt issuer, ≥21 days
remaining), the renewal timer state, and service health endpoints.

## Rollback

1. Stop the timer: `systemctl disable --now tailscale-cert-renew.timer`
2. Restore OMV config DB from the pre-deploy backup:
   `cp /root/config.xml.pre-tls-YYYYMMDD /etc/openmediavault/config.xml`
   followed by `omv-salt deploy run certificates nginx`
3. Revert the MinIO unit: remove the `-v .../certs` volume and
   `--certs-dir /certs` arguments, `systemctl daemon-reload && systemctl
   restart container-minio-app.service`
