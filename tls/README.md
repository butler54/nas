# TLS for nas.story-beta.ts.net (OMV Web UI + MinIO)

End-to-end TLS for the NAS using Let's Encrypt certificates issued through
Tailscale's built-in certificate authority integration, served for:

| Service | Endpoint | TLS terminator |
|---|---|---|
| OMV web UI | `https://nas.story-beta.ts.net/` (nginx `:443`) | nginx (OMV-managed) |
| MinIO S3 API | `https://nas.story-beta.ts.net:9000` | MinIO (`--certs-dir`) |
| MinIO console | `https://nas.story-beta.ts.net:9001` | MinIO (`--certs-dir`) |

The web UI is HTTPS-only via redirect (finding #13): nginx keeps its `:80`
listener, but `deploy.sh` enables OMV's own "force SSL" setting — the
`forcessl` boolean in the `conf.system.webadmin` config DB object — and
salt-deploys nginx, so plain-HTTP requests are answered with a `301` to
the `https://` URL instead of a cleartext `200`. OMV admin credentials can
no longer be posted in plaintext on the LAN or over Tailscale. Setting the
OMV flag (rather than hand-editing the salt-rendered nginx site) means the
redirect survives OMV GUI "apply" operations; if the
`conf.system.webadmin` model cannot be read, deploy logs a warning and
skips this step instead of failing.

## How it works

```
systemd timer (weekly, randomized)
  └─ tls-cert-renew.sh
       ├─ single-flight: flock /run/tls-cert-renew.lock (overlapping run exits 0)
       ├─ wait for real tailnet connectivity: BackendState=Running (≤24×5s)
       ├─ tls-patch-minio-unit (self-heal): re-apply the MinIO unit TLS
       │    patch (read-only certs volume + --certs-dir) if the unit was
       │    regenerated without them — before any restart logic runs, so
       │    MinIO can never come back HTTP-only with renewal failing forever
       ├─ tailscale cert nas.story-beta.ts.net --min-validity=720h   (timeout 300s)
       │    (requests ≥ RENEW_AT_DAYS=30 of remaining validity, so a cached cert
       │     ageing past 30 days forces a fresh issuance; 90-day LE certs — the
       │     renewal window is pinned by the script, not daemon internals)
       │    └─ sanity: SAN must include the hostname, staged key must match
       │       the staged cert (public-key comparison), ≥14 days remaining (MIN_DAYS_REMAINING)
       ├─ progress check (every run, before the no-op exit): if the staged cert is
       │    unchanged from the last recorded fingerprint (/var/lib/tls-renew/last-fp)
       │    AND has <30 days left, fail loudly — tailscale returned the cached cert
       │    despite the --min-validity request, so the issuance path may be broken
       │    (tailnet HTTPS disabled, ACL/account change) and a no-op would be a lie
       ├─ pin the OMV DB object's uuid from nginx's own ssl_certificate line
       │    (/etc/ssl/certs/openmediavault-<uuid>.crt) — never objs[0]
       ├─ if any end-state is stale (files, OMV DB, salt-rendered nginx cert, :443/:9000 served certs):
       │    ├─ install /etc/tailscale-certs/nas.story-beta.ts.net.{crt,key}      (root:root, key 0600)
       │    ├─ install /etc/tailscale-certs/minio/{public.crt,private.key}       (s3:users, key 0400)
       │    │    (dir itself root:users 0755, only CAs/ is s3-owned; mounted :ro — finding #9)
       │    │    (all four written as .new siblings first, then renamed into place)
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
- **Key↔certificate pair validation** (finding #6): before anything is
  touched, the staged key must belong to the staged certificate — the
  public keys are compared (`openssl x509 -pubkey` vs `openssl pkey
  -pubout`) and a mismatch aborts the run. A new certificate installed
  over an old key is a pair nginx cannot load; after the DB is updated
  from that mismatched pair and the host reboots, nginx cannot start at
  all. `verify.sh` applies the same pair check to the installed nginx
  and MinIO pairs.
- **Atomic install** (finding #6): all four destinations (primary
  cert/key, MinIO cert/key) are written as `.new` siblings first; only
  when every write has succeeded are they renamed into place. `rename(2)`
  is atomic, so an interrupted run or ENOSPC on the SD-card rootfs can
  never leave a half-updated pair on disk — the previous pair survives
  intact until the moment both replacements are certain to happen.
- **UUID pinning, not positional selection** (finding #7): the OMV config
  DB object is selected by the UUID nginx itself references — parsed at
  runtime from `ssl_certificate` in the webgui site config, whose
  salt-rendered filename is
  `/etc/ssl/certs/openmediavault-<uuid>.crt` — in both `renew.sh` and
  `verify.sh`, never `objs[0]`. If a second certificate object ever
  exists in the DB (GUI import, upgrade, restore), renewal fails loudly
  instead of overwriting an unrelated object while nginx keeps serving
  an untouched one; deriving the uuid from nginx's own reference means
  the two can never drift. An empty DB certificate field counts as
  differing, never as a trivial match (finding #22).
- **No secrets in this repository.** The MinIO systemd unit (which contains
  credentials) is patched in place on the NAS by `tls-patch-minio-unit.sh`
  (installed as `/usr/local/sbin/tls-patch-minio-unit`); only the patch
  logic lives here, and it logs only the changed fragments — never the
  unit contents.
- **MinIO unit provenance (now role-managed) and self-repair**: the
  `pod-minio.service` / `container-minio-app.service` units are
  converged by the ansible `minio` role
  (`ansible/roles/minio/templates/`, podman-generate-systemd shape):
  the container unit is 0640 root:root (its ExecStart embeds the vault
  credentials), the credential-free pod unit 0644. Historically the
  container unit's header said "This file is auto-generated by
  openmediavault ... WARNING: Do not edit this file" — that was already
  stale: the generating plugin (`openmediavault-s3`) was purged during
  the OMV 8 migration, so for a while nothing on the host regenerated
  the unit and editing it was safe. `tls/patch-minio-unit.sh`
  (installed by `deploy.sh` as `/usr/local/sbin/tls-patch-minio-unit`,
  mode 700) owns the TLS arguments: it idempotently ensures the `-v
  /etc/tailscale-certs/minio:/certs:ro` (read-only) volume and
  `--certs-dir /certs` are present (including repairing malformed
  variants from earlier revisions), creates the certs dir layout with
  the `s3` user's uid/gid resolved dynamically *before* patching, and
  never prints the unit contents (ExecStart contains credentials).
  The role templates bake both arguments into the rendered ExecStart,
  so the patcher is a no-op against the rendered units; it is kept
  because both `deploy.sh` and `renew.sh` run it — the weekly renewal
  re-patch is what makes a unit that lost its TLS arguments
  self-healing (without it, such a unit would come back HTTP-only, the
  renewal's restart logic could never repair it, and every subsequent
  renewal would fail on the identity check while MinIO silently served
  plaintext). `verify.sh` asserts the unit still carries both arguments
  and that the patcher is installed (detection). Residual risk: if the
  role templates ever drop the TLS arguments — or another manager
  (reinstalled OMV plugin, restored OMV backup) takes the unit over —
  the patcher will keep re-adding them over its writes; reconcile the
  two manually instead of relying on that fight.
- **Read-only certs mount + root-owned certs dir (finding #9)**: the
  MinIO certs volume is mounted `:ro`, and
  `/etc/tailscale-certs/minio` is `root:users` 0755 — only `CAs/`
  inside it is owned by the MinIO user (0750; the one subtree MinIO
  writes, for client-CA files). Anything running as the MinIO uid
  (the internet-adjacent S3 server) can therefore neither mutate its
  own served certificate nor write arbitrary files into the certs
  dir. `:ro` is safe because the historical failure ("Unable to
  create certs CA directory at /certs/CAs: read-only file system",
  MinIO 2022) was `os.MkdirAll` on a **non-existent** directory —
  `MkdirAll` succeeds without writing when the directory already
  exists, and the patcher pre-creates `CAs/`. The patcher creates the
  parent with `install -d` *without* `-o/-g` (ownership is set only
  at creation, so an existing dir is never re-chowned and manual
  tightening survives weekly re-runs), enforces modes with an
  idempotent `chmod`, and carries a one-time migration that chowns a
  parent still owned by the MinIO user (earlier revisions) back to
  `root:users`. On-NAS verification after MinIO restarts:
  `podman logs minio-app` must NOT show the "Unable to create certs
  CA directory" error — a clean start proves the read-only mount
  holds. `verify.sh` asserts both the `:ro` mount and that the certs
  dir is not owned by the MinIO user.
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
- The MinIO pod running via the `pod-minio.service` /
  `container-minio-app.service` units (converged by the ansible `minio`
  role; unmanaged by OMV since the OMV 8 migration).

## Deploy

Run on the NAS as root from a checkout of this directory:

```bash
./deploy.sh
```

Idempotent: safe to re-run. See the comment header in `deploy.sh` for
environment overrides (`TS_HOSTNAME`).

Notes on per-run side effects:

- the run enables OMV's "force SSL" (`forcessl` in
  `conf.system.webadmin`) and salt-deploys nginx, so plain `:80` requests
  are redirected (301) to https; already set on a re-run means a no-op,
  and an unreadable `conf.system.webadmin` model is a warning + skip, not
  a failure
- each run takes a fresh config DB backup at
  `/root/config.xml.pre-tls-<timestamp>` (it contains a TLS private
  key) and then prunes older `config.xml.pre-tls-*` backups, keeping
  the newest 3 — so key-bearing backups no longer accumulate without
  bound
- the historic lego state is archived to the RAID-backed
  `os_upgrade_backup` directory only after the script confirms that
  path lives on a mounted, non-root filesystem; if the RAID is not
  mounted, the run dies instead of archiving to the SD-card root
  filesystem and deleting `/root/.lego`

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

Every run also re-applies the MinIO unit TLS patch (`tls-patch-minio-unit`)
before fetching the certificate, so a unit that lost its TLS arguments —
a hand-edit, a role-template change, etc. — is repaired automatically
within one renewal cycle (see the unit-provenance note above).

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
  still carries `--certs-dir /certs` and the read-only certs volume
  (`-v ...:/certs:ro`), the certs dir is **not** owned by the MinIO
  user (finding #9), and the self-heal patcher
  (`/usr/local/sbin/tls-patch-minio-unit`) is installed
- the OMV config DB object — selected by the uuid nginx references, never
  positionally — matches the installed certificate; an empty DB certificate
  field counts as differing, not as a trivial match
- the renewal timer is active **and** enabled; the renewal service is not
  in a failed state and its last result is `success`
- service health endpoints respond over HTTPS
- the web UI's plain `:80` listener redirects to https: a request to
  `http://127.0.0.1/` must answer 301 (or 308), never a cleartext 200 —
  the UI is HTTPS-only via redirect (finding #13)

### Verify (21 days) vs renew (30-day request / 14-day floor): deliberate

The relationship between verify's `MIN_DAYS_REMAINING=21` and renewal's
`RENEW_AT_DAYS=30` request / `MIN_DAYS_REMAINING=14` install floor is
designed, not a bug. Every weekly renewal asks `tailscale cert` for at
least 30 days of remaining validity (`--min-validity 720h`), and Let's
Encrypt certificates are valid for 90 days, so a healthy deployment is
reissued a fresh certificate as soon as the cached one ages below the
30-day request — the served certificate keeps roughly a month or more of
life even allowing for weekly-run drift. Verify's 21-day floor sits just
under that healthy minimum and above renewal's own 14-day
refuse-to-install floor: if the served certificate has aged past 21 days,
the weekly renewal has already been failing to issue a fresh certificate
for weeks, so verify — and with it the monit check — alerts before the
renewal's 14-day hard floor trips and long before actual expiry. In
other words, verify failing on days-remaining while renewal still reports
margin is intentional early warning, not an inconsistency.

## Rollback

1. Stop the timer: `systemctl disable --now tailscale-cert-renew.timer`
2. Restore OMV config DB from the pre-deploy backup:
   `cp /root/config.xml.pre-tls-YYYYMMDD /etc/openmediavault/config.xml`
   followed by `omv-salt deploy run certificates nginx`
3. Revert the MinIO unit: remove the `-v .../certs:ro` volume and
   `--certs-dir /certs` arguments, `systemctl daemon-reload && systemctl
   restart container-minio-app.service`. Note: steps 1–2 do not revert
   MinIO — it keeps serving TLS until the certs volume is removed here,
   after which it is HTTP-only. (If MinIO ever fails to start
   with "Unable to create certs CA directory at /certs/CAs" under the
   read-only mount, `CAs/` was lost — re-run `tls-patch-minio-unit` to
   recreate it; dropping `:ro` back to a read-write mount is the
   last-resort rollback only.)
4. Remove the failure alerting: `rm /etc/systemd/system/tls-cert-alert@.service
   /usr/local/sbin/tls-cert-alert.sh /usr/local/sbin/tls-patch-minio-unit
   /etc/monit/conf.d/tls-cert.conf
   /var/lib/tls-renew/FAILED` followed by `systemctl daemon-reload &&
   systemctl reload monit`
