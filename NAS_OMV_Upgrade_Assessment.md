# NAS Assessment & OMV 8 Upgrade Report

**Host:** `nas` (`nas.story-beta.ts.net`, Tailscale 100.102.229.31)
**Assessment date:** 27–30 Nov 2026
**Prepared for:** Upgrade/replatform pathway decision
**Method:** Read-only SSH inspection (pre-execution), Debian Security Tracker research, mirror availability tests

---

## 1. Executive summary

| Dimension | Verdict |
|---|---|
| OMV currency | ❌ **3 major versions behind.** Running OMV 6.9.16-1 "Shaitan" (final 6.x). Current release is OMV 8.x "Synchrony" (8.7.1, Nov 2026, Debian 13). OMV 6 and OMV 7 are both EOL. |
| Debian packages / CVEs | ❌ **Effectively unpatchable and unpatched.** Last security update applied **Apr 2025** (19 months). 84 pending security updates. Debian 11 LTS ended **31 Aug 2026**; the regular mirrors have **pruned the bullseye package pool** (404s), so even those 84 fixes can no longer be installed from configured sources — only from `archive.debian.org` (verified serving). Installed core packages (OpenSSH 8.4p1, OpenSSL 1.1.1w, Samba 4.13, nginx 1.18, PHP 7.4) are 2020–2021 era with dozens of known CVEs fixed in later releases; the Debian Security Tracker no longer tracks bullseye at all. |
| apt health | ❌ **Broken in two ways:** (1) OMV-Extras signing key `326A835E697B890A` **expired 2026-02-09**; (2) bullseye removed from `security.debian.org` / `deb.debian.org` pools. OMV's own update job has been failing with 404s since at least Nov 2026. |
| System health | ⚠️ **Fundamentals good, ageing platform.** RAID5 [UUUU], SMART PASSED on all disks (3 drives at ~87,600 power-on hours ≈ 10 years), XFS 46% used, no failed units, load/memory fine. But: `systemd-resolved` crashes ~2×/day (known bullseye systemd 247 bug), VT-d DMAR errors in dmesg, **root filesystem on an SD card** (11.5 MB/s, wear risk), 2012-era CPU, and **no unattended-upgrades installed** (root cause of patch drift). |

**Recommendation:** Iterative in-place upgrade **OMV 6 → 7 → 8** (Debian 11 → 12 → 13) after making apt healthy via `archive.debian.org`, preserving **Tailscale** (repo re-pointed per hop) and **Syncthing** (distro-agnostic repo). Full rollback insurance via SD-card image. *This pathway was selected and is being executed — see §6–7.*

---

## 2. System characterization

### Hardware
- **CPU:** Intel Xeon E3-1220L v2 @ 2.30GHz (Ivy Bridge, 2012, 4 threads). Supports x86-64-v2 → compatible with Debian 13.
- **RAM:** 16 GB (3.0 GB used), 16 GB swap on sde5.
- **Boot:** BIOS (not UEFI), grub-pc 2.06.
- **OS disk:** 119 GB "Internal_SD-CARD" (`/dev/sde`) — sde1 103 GB ext4 root (22% used, 76 GB free), sde5 16 GB swap. **Root on SD card is a reliability concern.**
- **Data:** 4× 4 TB WD Red (3× WD40EFRX ~87.6k hours ≈ 10 yrs; 1× WD40EFPX ~17.4k hours, replaced ~2 yrs ago) in **RAID5** (`md0`, 11.18 TB, XFS, quotas, internal bitmap).
- **Misc:** a 256 MB "LUN_01_Media_0" device (card reader, unused).

### Software
- **OS:** Debian 11 (bullseye), kernel **6.1.90-1~bpo11+1** (backports, May 2024 — itself 18 months stale).
- **OMV:** 6.9.16-1 Shaitan (latest 6.x) + plugins: omv-extras, clamav, cputemp, diskstats, downloader, filebrowser, **s3 (drives the MinIO pod)**, snmp, usbbackup.
- **Must-keep services:** Tailscale 1.104.7 (repo pinned to `bullseye`), Syncthing 1.30.0 (`apt.syncthing.net`, distro-agnostic suite), MinIO (podman pod: `pod-minio` + `container-minio-app`, salt-rendered units, unmanaged by dpkg).
- **Other services:** Samba (`photos` share), NFS (`/export/kube-nfs` → 192.168.1.30 k8s node), nginx/php7.4 (OMV web UI), podman + docker daemons, postfix, prometheus-node-exporter, collectd, monit, chrony, avahi/wsdd, ClamAV.
- **Data layout:** `/srv/dev-disk-by-uuid-…/` shares: photos, dbs, syncthing, s3, docker, plex, monitoring, kube-config, phd_backups, google-backup, curated_photos, Movies/Music/TV (empty), Config.

---

## 3. Currency assessment

### 3.1 Against current OMV releases

| Release | Codename | Base | Status | This system |
|---|---|---|---|---|
| OMV 6.9.16 | Shaitan | Debian 11 | EOL | ✅ installed (latest 6.x) |
| OMV 7.x | Sandworm | Debian 12 | EOL Jun 2026 | — |
| **OMV 8.7.1** | **Synchrony** | **Debian 13** | **Current (Nov 2026)** | ❌ 3 majors behind |

The installed `omv-release-upgrade` script targets 7.0/Sandworm only; reaching OMV 8 requires **two hops** (6→7→8). OMV 8 is 64-bit only — this host is amd64, so it qualifies.

### 3.2 Debian package / CVE state

- **Last successful upgrade: 26 Apr 2025.** `unattended-upgrades` is **not installed** — nothing patches automatically.
- **84 pending security updates** (OpenSSH u6→u7, OpenSSL u5→u8, Samba u7→u8, nginx, PHP 7.4, glibc, sudo, tzdata, grub, …), all from `bullseye-security`.
- **Bullseye LTS ended 31 Aug 2026.** Verified live: `security.debian.org` and `deb.debian.org` return **404** for bullseye pool files; `archive.debian.org` returns **200** for the same files. Local apt lists for Debian repos last refreshed **12 Sep 2026** and are now frozen.
- **Debian Security Tracker has dropped bullseye** from its release tables — the installed versions are no longer evaluated at all. Representative findings for installed versions:
  - **OpenSSH 8.4p1-5+deb11u6** (2020 codebase): pending u7 fixes 2025-era CVEs; the 2026 CVE series (CVE-2026-59995…106589, incl. DoS and authorized_keys handling flaws) are fixed only in OpenSSH 10.4–10.6 (Debian 13 ships 10.0p1+ with trixie security support).
  - **OpenSSL 1.1.1w-0+deb11u5**: 1.1.1 is upstream-EOL; the 2026 QUIC/CMS/ASN.1 CVE series affects 3.x, but bullseye's 1.1.1 line receives nothing further regardless.
  - **Samba 4.13.13-1~deb11u7** (2021 codebase): multiple 2026 CVEs (e.g. CVE-2026-58218 unauthenticated DNS, CVE-2026-58221 LDAP domain takeover, CVE-2026-6949 TSIG crash) are fixed only in 4.22+ (Debian 13).
  - The client also logs **"store now, decrypt later" post-quantum SSH warnings** — the OpenSSH 8.4 kex lacks PQ algorithms.
- **Conclusion:** even after applying the 84 archived updates, the system reaches only its *final bullseye state* — permanently frozen, no future security fixes, no CVE tracking. Only Freexian ELTS (paid) would extend bullseye. **Replatforming to Debian 13 via OMV 8 is the only supported secure destination.**

### 3.3 apt breakage detail

1. **Expired key:** OMV-Extras key `326A835E697B890A` (in `/usr/share/keyrings/omvextras.gpg` and `/etc/apt/trusted.gpg`) expired **2026-02-09**.
2. **Pruned pool:** bullseye packages removed from live mirrors (404s in `omv-engined` logs, Nov 15 2026).
3. All other keyrings valid (OMV key no expiry; Debian archive keys 2027–2031; Tailscale/Syncthing no expiry).

---

## 4. Health assessment

| Check | Result |
|---|---|
| RAID5 `md0` | ✅ active, 4/4 [UUUU], no failed/spare, sync idle |
| SMART (all 5 devices) | ✅ PASSED; 0 reallocated / 0 pending sectors; temps 32–37 °C |
| Disk ageing | ⚠️ 3 of 4 array drives at **~87,600 hours** (10 yrs) — plan replacement cadence |
| Filesystem | ✅ XFS on md0, 46% used (6.0 TB free), no errors in logs |
| Failed systemd units | ✅ none |
| Monit | ✅ system OK, load 0.1–0.2, memory 21%, swap 0.1% |
| `systemd-resolved` | ❌ **crashes ~2×/day** (assertion `DNS_TRANSACTION_IS_LIVE`, known systemd 247 bug; fixed by bookworm's systemd 252). 17 crashes since 1 Oct 2026. Caused at least one SSH-name resolution failure during this assessment. |
| dmesg | ⚠️ VT-d DMAR "DMA PTE already set" errors (Ivy Bridge IOMMU quirks; not storage-related) |
| Root device | ⚠️ SD card, ~11.5 MB/s sustained read; wear/latency risk during heavy upgrades |
| Containers | ✅ MinIO pod (podman) up 3 weeks; docker daemon running but unused |
| Networking | Tailscale healthy; sshd on 0.0.0.0:22 (LAN fallback available); NFS client 192.168.1.30 |

---

## 5. Upgrade pathway (selected)

**Chosen: iterative in-place upgrade, two hops** (vs. fresh-install replatform), because data RAID is cleanly separated from the OS disk and the user requires service continuity.

### Constraints honored
- **Tailscale** (network path): repo is codename-pinned → re-pointed (`bullseye→bookworm→trixie`) *before* each hop; state in `/var/lib/tailscale` preserved; minute-resolution watchdog cron restarts `tailscaled` if it dies; sshd also listens on LAN as fallback.
- **Syncthing**: repo is distro-agnostic; no action needed.
- **MinIO**: `openmediavault-s3` has **no OMV 7/8 version** (verified against main/partner/omv-extras repos for sandworm & synchrony) — the plugin is left installed so the 6→7 upgrade drops it organically; the salt-rendered units (`pod-minio.service`, `container-minio-app.service`) are dpkg-unowned and survive unmanaged. Main risk is the podman 3→4→5 double jump; mitigation: pre-recorded podman state + `podman system migrate` on failure.
- **All other plugins** purged pre-upgrade (incl. omv-extras, which also eliminates the expired-key problem).

### Phases
- **Phase 0 — Insurance:** full SD-card image (gzip) + config backups to RAID (`os_upgrade_backup/2026-11-30/`): `/etc`, Tailscale state, dpkg selections, apt sources, MinIO units, podman inspect, mdadm detail, OMV config DB.
- **Phase 1 — Healthy bullseye:** purge omv-extras + unused plugins; repoint bullseye/bullseye-security to `archive.debian.org` (+`Check-Valid-Until false`); apply the 84 security updates; reboot; verify.
- **Phase 2 — OMV 7 (Debian 12):** flip Tailscale repo to `bookworm`; run `omv-release-upgrade` (whiptail bypassed, inside `screen`); dist-upgrade removes backports kernel, installs bookworm 6.1; reboot; verify (RAID → Tailscale → services → web UI w/ browser force-refresh); full patch via `omv-upgrade`; soak test.
- **Phase 3 — OMV 8 (Debian 13):** flip Tailscale repo to `trixie`; `omv-release-upgrade` again; reboot; verify; patch to 8.7.x.
- **Phase 4 — Hardening:** install `unattended-upgrades` (security origin), remove watchdog cron, verify MinIO/syncthing/SMB/NFS, (optional) migrate OS off SD card, re-add wanted OMV 8 plugins.

### Known rough edges anticipated
- php-fpm socket change → web UI 502 (restart php-fpm + nginx, hard-refresh browser)
- `console-setup` appears to hang during 7→8 (slow, not stuck)
- historical SHA-1/expired repo key failures (pre-cleared in Phase 1)
- `systemd-resolved` crashes disappear on bookworm's systemd 252

---

## 6. Execution log

| Time (AEDT) | Phase | Event |
|---|---|---|
| 30 Nov 12:23 | 0 | Backup dir created on RAID; config backup taken (etc/tailscale/OMV DB/podman state/mdadm) |
| 30 Nov 12:23 | 0 | Full-disk image started in `screen` (`osbackup`): `/dev/sde` → gzip → RAID. SD reads ~11.5 MB/s → ETA ~3 h |
| 30 Nov 12:23 | 0 | Tailscale watchdog cron installed (`/etc/cron.d/tailscale-watchdog`) |
| 30 Nov 12:23 | 1 | `/root/phase1.sh` staged (not yet executed — waiting for image completion) |
| 30 Nov 12:25 | 2 | `omv-release-upgrade-auto` (whiptail-neutralized, diff-verified: 2 lines changed) + `phase2.sh` staged |
| 30 Nov 15:26 | 0 | ✅ **Full-disk image complete** — `DD_EXIT=0`, 119 GB → 35 GB gzip on RAID |
| 30 Nov 15:31 | 1 | ▶️ Phase 1 executing in `screen`: purge of 8 plugins started, archive repoint + 84 security updates to follow |
| 30 Nov 15:40 | 1 | ✅ **Phase 1 complete** — `RC=0`, 84/84 security updates applied (OpenSSH u7, OpenSSL u8, Samba u8, nginx u8, …), 0 apt errors, 0 remaining upgrades, expired omv-extras key removed, all services healthy. bullseye now at final patched state. |
| 30 Nov 15:43 | 1 | Rebooted for hygiene (glibc/OpenSSL/SSH); clean boot in <1 min; RAID `[UUUU]`, all services active, MinIO pod recovered |
| 30 Nov 15:44 | 2 | ▶️ Phase 2 executing in `screen` (`phase2`): Tailscale repo → bookworm; `omv-release-upgrade-auto` running OMV 6→7 / Debian 11→12 dist-upgrade (~700 pkgs, est. 1–3 h). Drop-tolerant monitor active. |
| 30 Nov 16:05 | 2 | ⚠️ **Phase 2 failed cleanly at `apt-get update` (RC=100), zero packages changed.** Root cause: OMV's `20-apt-update-source-list` pre-script does a blind `bullseye→bookworm` sed, which combined with our Phase-1 archive repoint produced `archive.debian.org/debian bookworm` (nonexistent — bookworm is a live suite). Pre-scripts (incl. config DB backup, OMV repo → sandworm, usrmerge check) all completed; failure occurred before any package modification. |
| 30 Nov 16:10 | 2 | 🔧 Fixed `/etc/apt/sources.list` → `deb.debian.org` bookworm/bookworm-updates + `deb.debian.org/debian-security` bookworm-security; `apt update` verified clean. Dry-run sanity check: 493 up / 94 new / 68 removed; OMV → 7.7.24-7; kernel → bookworm 6.1.192; podman 3→4; Tailscale & Syncthing not in removal set. |
| 30 Nov 16:11 | 2 | ▶️ **Phase 2b executing** in `screen` (`phase2b`): resumed release-upgrade from failure point using the script's own dist-upgrade options (--force-confold, --allow-downgrades, --auto-remove, --no-install-recommends) + post.d scripts + `omv-upgrade`. Drop-tolerant monitor active. |
| 30 Nov 16:35 | 2 | ✅ Dist-upgrade complete: `RC=0`, 588 packages. Blocker handled: OMV 7's informational RAID msgbox (`95-mdadm-note`) was dismissed via `pkill whiptail`; whiptail watchdog armed for remainder. Transient apt lock contention (anacron `apt-daily` after cron restart) self-resolved. |
| 30 Nov 17:05 | 2 | ✅ **Phase 2 complete: OMV 7.7.24-7 on Debian 12 (bookworm)**, kernel 6.12.95 (bookworm-backports, pulled by OMV 7). |
| 30 Nov 17:10 | 2 | ✅ Post-reboot verification: RAID `[UUUU]`, Tailscale active, **systemd-resolved 0 crashes** (bullseye bug gone), syncthing/smbd/nfs/omv-engined/nginx/php8.2-fpm all active, MinIO pod up on podman 4, OMV web UI HTTP 200, NFS exports intact, **zero failed units**. (Note: OMV 7 core drops the RAID GUI page — array is kernel/mdadm-managed and unaffected; `openmediavault-md` plugin optional.) |
| 30 Nov 17:15 | 3 | ▶️ Phase 3 prep: full patch on sandworm via `omv-upgrade`, then Tailscale repo → trixie, then OMV 7→8 hop. |
| 30 Nov 17:12 | 3 | ▶️ **Phase 3 executing** in `screen` (`phase3`): Tailscale repo → trixie; `omv-release-upgrade-auto-8` (whiptail-neutralized 7→8 script). |
| 30 Nov 17:35 | 3 | ⚠️ Anticipated mid-upgrade GUI **502** (PHP 8.2→8.4 transition, nginx still pointed at old socket). |
| 30 Nov 17:44 | 3 | ✅ Dist-upgrade complete (`RC=0`, 589 pkgs): **OMV 8.8.0-2 on Debian 13 (trixie)**. Fixed 502: `omv-salt stage run deploy` regenerated nginx/php config → php8.4 socket; RPC endpoint verified end-to-end (JSON-RPC response). |
| 30 Nov 17:50 | 3 | ✅ Rebooted into **kernel 6.12.117+deb13**. Brief timeout window during first-boot settle (salt deploy + all services on 4-thread CPU); GUI verified externally via Tailscale: HTTP 200 in ~0.6 s. |
| 30 Nov 17:55 | 3 | ✅ **Final verification all green**: RAID `[UUUU]`, resolved 0 crashes, all services active, **zero failed units** (user@0/podman-restart flaps settled), MinIO up on podman 5, NFS exports intact, 0 pending updates. |
| 30 Nov 18:00 | 4 | ✅ **Hardening complete**: `unattended-upgrades` configured (OMV 8 config, Debian security origin, timers armed, dry-run clean); Tailscale watchdog cron removed; 8 old kernels purged (5.9/5.10/6.1.90/6.12.95 — only trixie 6.12.117 remains); archive apt conf removed. |
| 30 Nov 18:35 | 4 | ⚠️ GUI "apply pending changes" failed: orphaned salt state from `openmediavault-s3` (which had quietly upgraded to 7.0.3-1 during the 6→7 hop, then broke OMV 8's avahi deploy with `Jinja 'services' is undefined`). Fixed: purged plugin, removed its salt states, full deploy → **Succeeded / Failed: 0**. |
| 30 Nov 18:41 | 4 | 🔧 Purge stopped the MinIO services (expected side effect). **Restored from unit backups**: re-installed `pod-minio`/`container-minio-app` units, re-tagged the existing local image (`docker.io/minio/minio:latest` → `quay.io/minio/minio:latest`, identical bits), restarted. Verified: pod active, ports 9000/9001 listening, `minio/health/live` HTTP 200, console HTTP 200. MinIO now runs as plain systemd services (unmanaged by OMV, per "leave as is"); unit backups kept in `/root/minio-units-backup/` and in the Phase 0 RAID backup. |
| 30 Nov 19:0x | net | 🔧 Post-upgrade network change: added Tailscale subnet route `192.168.1.12/32` via `tailscale set --advertise-routes=0.0.0.0/0,::/0,192.168.1.31/32,192.168.1.12/32` (preserving exit-node + existing .31 route). NAS reaches .12 at 0.3 ms (same /23 LAN). Pending: route approval in Tailscale admin console + client-side subnet-route acceptance. |

## 8. TLS deployment for nas.story-beta.ts.net (1 Dec 2026)

**Scope:** replace the historic TLS attempts (expired LE cert for `nas.thebutlers.me` imported in the OMV DB, leftover lego state, idle certbot timer) with Tailscale-issued Let's Encrypt certs for `nas.story-beta.ts.net` only, covering the OMV web UI (nginx :443), MinIO API (:9000) and MinIO console (:9001), with automatic renewal.

**Mechanism:** weekly systemd timer → `tls-cert-renew.sh` — `tailscale cert` (no-op unless <30 days remain) → end-state change detection (files + OMV config DB + what MinIO actually serves) → OMV DB object updated in place (same UUID) → `omv-salt deploy run certificates nginx` (graceful reload) → MinIO restart only when not serving the current cert. Implementation lives in the `nas` repo (`tls/`, PR #1 + fix commits `72ad4ce`/`f9cd84d`/`4e90af2`/`3fba674`); no secrets committed (MinIO unit patched in place on the NAS).

**Issues hit and fixed during deployment:**
1. Wrong OMV model ID hardcoded inside renew.sh's python (`conf.service.*` vs `conf.system.*`) — parameterised
2. File-based change detection skipped remaining steps after a partial failure — rewritten end-state based (self-healing)
3. Timer enabled but not started (`enable` vs `enable --now`)
4. `:ro` certs mount rejected by MinIO (must create `CAs/` at startup) — writable mount, key protected by mode 0400, `CAs/` pre-created
5. verify.sh grepped the wrong openssl string ("won't expire" vs "will not expire")

**End state (verified, all checks pass):** :443/:9000/:9001 serve `CN=nas.story-beta.ts.net` (Let's Encrypt, expires 1 Mar 2027); external checks via Tailscale HTTP 200 with valid chain; OMV DB consistent; renewal timer active; manual run takes the no-op path correctly. certbot purged; lego state archived to the RAID. A DeepSeek V4.1 Flash senior-engineer review was dispatched over the deployment; findings triaged into fix PRs (see §9).

## 9. TLS deployment review & fix pipeline (1 Dec 2026)

**Review:** DeepSeek V4.1 Flash senior-engineer subagent, high-effort, read-only over repo HEAD + live NAS state. Verdict: deployment correct and live state healthy; "would not roll it back"; **not yet safe unattended** — verification checks validity where it needs identity, and no working alert path exists. 26 findings: **2 critical, 3 high, 8 medium, 8 low, 5 informational**. Key ones:

- **#1 (critical):** renewal can enter a permanently-stuck "everything installed" state (detection never checks what nginx actually serves on :443, the salt-rendered cert file, or MinIO's public.crt; final verify checks expiry only) — stale-cert-forever failure mode
- **#2 (critical):** no working alerting — postfix relay (SendGrid) credential is dead with 514 messages queued; no OnFailure/monit check; verify.sh not installed on the box
- **#3–#5 (high):** renewal window not pinned (`tailscale cert --min-validity` unset); oneshot timeout infinite (hung run blocks all future renewals); MinIO unit patch only runs at deploy time
- **#6–#13 (medium):** no key↔cert pair validation; DB object selected by index not UUID; weak readiness gate; s3-writable certs dir; preflight key written to predictable /tmp path; verify.sh misdiagnoses near-expiry as "no certificate"; verify coverage gaps; cleartext :80 without redirect

**Fix pipeline:** 13 medium+ findings grouped into 10 PRs by mechanism (each PR body maps finding numbers), implemented sequentially by GLM 5.3 software-engineer subagents, each reviewed, merged, deployed to the NAS and re-verified before the next. Low findings folded into related PRs. Informational items recorded: OMV DB key readable by webgui group (OMV design), SD-card write volume negligible, MinIO image frozen at 2022 release (upgrade backlog).

| PR | Findings | Topic |
|---|---|---|
| 1 | #1, #23, #14 | Identity-based verification + explicit nginx reload |
| 2 | #11, #12 | verify.sh overhaul (checkend collapse, coverage) + install on NAS |
| 3 | #2 | Alerting: OnFailure unit, monit check |
| 4 | #3 | Pinned renewal window + progress detection |
| 5 | #4, #8, #15, #20 | Timeouts, flock, readiness gate, unit hardening |
| 6 | #5 | MinIO unit self-repair in renew.sh |
| 7 | #6, #7, #22 | Pair validation, atomic install, UUID pinning |
| 8 | #9, #16 | MinIO certs dir hardening, uid/gid resolution |
| 9 | #10, #17, #18, #19 | deploy.sh hygiene (mktemp preflight, guards, pruning) |
| 10 | #13, #21 | HTTP→HTTPS redirect, README accuracy |

**User action required (outside pipeline):** the postfix relay credential for `smtp.sendgrid.net` is dead ("Maximum credits exceeded", 514 messages queued) — every OMV email alert (RAID, SMART, mdadm) is being silently dropped. Fix the SendGrid account/credential or switch the relayhost; then `postsuper -r ALL` to requeue.

### Pipeline execution log (all PRs merged → deployed → live-verified)

| PR (GitHub) | Findings | Live validation |
|---|---|---|
| #2 | Critical #1, #23, #14 | no-op run + controlled corruption test (deleted MinIO cert → self-healed, no restart) |
| #3 | #11, #12 | verifier installed, ALL CHECKS PASSED (+ calibration commit for OMV's 640 root:root key rendering) |
| #4 | Critical #2 | OnFailure chain fired live (journald + marker + wall); monit check OK |
| #5 | High #3 | 89-day margin logged, progress state recorded, clean no-op |
| #6 | High #4, #8, #15, #20 | unit properties confirmed (10min timeout, hourly retry, hardening); clean run |
| #7 | High #5, #16-p, #18-p | simulated HTTP-only unit → self-repaired; exposed + fixed a real regex-anchor bug (2 follow-up commits `10266b4`, `3fdf301`) |
| #8 | #6, #7, #22 | clean no-op with pair validation + UUID pinning active |
| #9 | #9, #16 | `:ro` mount live-validated (MinIO 2022 starts cleanly with pre-created CAs/); ownership migrated to root:users; buckets verified readable |
| #10 | #10, #17, #18-r, #19 | full idempotent deploy green; backups pruned 5→3; no /tmp residue |
| #11 | #13, #21 | `:80` → 301 redirect (local + external), forcesslonly=true in OMV DB, GUI 200 over HTTPS (+ fix commit `36c99ac` for OMV 8's renamed `conf.webadmin`/`forcesslonly` model) |

**Bugs caught by the babysit loop beyond the review findings** (each fixed + committed): OMV key-mode false alarm, volume-anchor regex transposition, two-space anchor fragility, wrong OMV model names for the force-SSL flag. Total: 11 merged PRs + 6 direct fix commits on `main` (HEAD `36c99ac`).

### Final state (1 Dec 2026, ~15:00 AEDT)

- `https://nas.story-beta.ts.net` (OMV UI), `:9000` (MinIO API), `:9001` (MinIO console) — Let's Encrypt via Tailscale, expires 1 Mar 2027, externally verified (`ssl_verify: 0`)
- Plain `:80` → **301 redirect** to HTTPS (OMV `forcesslonly`, survives GUI applies)
- Renewal: weekly timer, pinned `--min-validity 720h`, broken-issuance detection, single-flight, fully timeout-bounded, hourly retry on failure, OnFailure alert chain (journald + marker + wall + optional webhook) + monit check — `tls-cert-verify`: **39/39 checks PASS**
- MinIO: read-only certs mount, root-owned certs dir, weekly unit self-repair
- Repo: `tls/` module is the auditable source of truth; installed scripts byte-track `main`

### Remaining follow-ups (user decisions, not blockers)
1. **SendGrid credential** — dead relay; all OMV mail alerts dropped (see above)
2. **MinIO image refresh** — frozen 2022 build cannot read its own on-disk internal metadata (`xl header v3` errors on `.minio.sys` config/IAM/stats); bucket data verified readable (`psql-backup`, `psql-backup-2`), API functional, but the image should be updated to a current release and the deployment re-validated
3. Optional: set `TLS_ALERT_WEBHOOK_URL` in `/etc/default/tls-cert-alert` for push alerting (e.g. ntfy)

## 10. IaC capture — Phase 0 outcomes (31 Dec 2026)

Before codification began, the live host was brought to a clean, supportable state (all changes backed up on the RAID under `os_upgrade_backup/`):

- **MinIO replatform**: upstream `minio/minio` images no longer exist (repo archived Apr 2026, Docker Hub repo deleted Sep 2026, Quay closed to anonymous pulls, dl.min.io 410). Per decision: switched to **Chainguard** `cgr.dev/chainguard/minio` RELEASE.2026-12-21 (digest-pinned `sha256:b0fc52c1…`), image tarballs + full data snapshot archived. Found and consolidated a **Dec 25 systemd drop-in** that was masking the unit's ExecStart (added `MINIO_SERVER_URL`/`MINIO_BROWSER_REDIRECT_URL` env + resolv/hosts mounts — preserved in the merged unit).
- **xl v3 forensics**: the `decodeXLHeaders: Unknown xl header version 3` errors traced to a Jan-2025-era writer's internal metadata (6 files + caches) — quarantined; server logs clean for the first time since Jan 2025. Bucket objects written by the running server lineage are healthy; `tfstate` bucket verified end-to-end (both state files current and readable — it is the Terraform backend).
- **`psql-backup`/`psql-backup-2` deleted** (user decision): backup data was 18 Apr–7 May 2025 only, in v3-unreadable form, pipeline long dead. Payloads remain extractable from the archived data snapshot.
- **Docker CE removed** (user decision; podman runs MinIO): packages purged, `/var/lib/docker` (392 KB of 4-year-dead containers) removed. `apt autoremove` casualty (runc) restored; a superseded 7.3.4 backports kernel was correctly autoremoved (running 6.12.117 + 7.3.8 remain).
- **Scaffold landed** (`20480f7`): `ansible/` with pinned collections (artis3n.tailscale 1.3.0, benleppke.syncthing 0.9.0, containers.podman 1.21.2, amazon.aws, community.general), inventory, keychain-backed Ansible Vault (MinIO creds, Syncthing identity/API key/GUI creds), sanitized live-state capture bundle, ordered `site.yml`.

Role build pipeline (GLM 5.3 builders + Inkling 2 Small reviewers, PR per role): common+storage, tailscale+tls+node_exporter, omv, minio, syncthing, terraform/tailscale, then the idempotence demonstration.

### Pipeline outcome (31 Dec 2026)

All code merged to `main`, every PR through the GLM-builder → Inkling-reviewer loop:

| PR | Content | Review outcome |
|---|---|---|
| #15 | scaffold + common + storage (+ swept-in tailscale/tls/node_exporter) | 3 blockers fixed (salt-owned mdadm.conf, hostname fight); the swept roles reviewed separately post-merge |
| follow-ups | tailscale fresh-registration safety, tls hostname plumbing, node_exporter verify | 2 blockers (ephemeral node default, fail-closed probe) + 5 advisories fixed |
| #16 | omv role (read-compare-omv-rpc-write over 14 config models) | 5 blockers fixed (Config.set replace-semantics data loss, email password drop, wrong RPC method, privilege non-convergence, macoscompat flip-flop); re-review APPROVE |
| #17 | minio role (unit templates with baked-in TLS, buckets) | 0640 credential-bearing unit, hardened asserts, stale hosts pins dropped |
| #19 | syncthing role (identity seed, GUI TLS, REST converge) | 2 blockers fixed (invalid multi-address GUI, group_vars shadowing) + default-template-PUT mitigations |
| #21 | terraform tailnet slice | exitNode autoApprover added; replace-semantics + destroy warnings documented; import guidance |

**Review pipeline stats:** 5 Inkling reviews, 15 blocking findings, all resolved; every finding traced to OMV/Tailscale/Syncthing/provider source, not surface inspection.

**Remaining (blocked on operator):** ~~NAS SSH key~~ → **DONE — finale executed 31 Dec 2026.**

### Finale: live converge + idempotence demonstration (31 Dec 2026)

| Gate | Result |
|---|---|
| Run 1 (first converge) | `ok=110 changed=7 failed=0` — captured reality |
| Run 2 | **`changed=0`** |
| Run 3 (`--check --diff`) | **`changed=0 failed=0`** — clean |
| Run 4 (post-fixes re-verify) | `changed=0` |
| Live verification | tls-cert-verify ALL CHECKS PASSED; all 8 critical services active; syncthing GUI converged to **tailnet-only TLS** (`https://100.102.229.31:8384` → 200); MinIO + OMV UI 200; tailscale Running |

Five live-converge issues found and fixed (each committed): host_vars loading, apt conflicting-Signed-By from legacy `.list` files, the OMV shared-folder ownership convention (root:users 2775), ansible-core 2.22 getent fact shape, and check-mode probe handling. Full report: `ansible/docs/idempotence-report.md`.

**The NAS configuration is now codified and reproducible**: `ansible-playbook playbooks/site.yml` converges the host from any drift state; the vault carries the secrets; the capture bundle documents the source of truth; the Terraform slice manages the tailnet control plane (see its README for the import-before-apply hazard).

*(pipeline execution log appended below)*

## 7. Final state (30 Nov 2026, ~18:00 AEDT)

| Component | Before | After |
|---|---|---|
| OMV | 6.9.16-1 Shaitan (EOL) | **8.8.0-2 Synchrony (current)** |
| Debian | 11 bullseye (LTS ended, pool pruned) | **13 trixie (current stable)** |
| Kernel | 6.1.90 backports (May 2024) | **6.12.117 (trixie, signed)** |
| Security patches | 84 pending, unpatchable, none since Apr 2025 | **0 pending; unattended-upgrades armed** |
| OpenSSH / OpenSSL / Samba / nginx / PHP | 8.4p1 / 1.1.1w / 4.13 / 1.18 / 7.4 (2020–21 era) | 10.0p1 / 3.5 / 4.22 / 1.14+ / 8.4 (tracked, patched) |
| systemd-resolved | ~2 crashes/day | **0 crashes** |
| Tailscale | 1.104.7 (bullseye repo) | 1.104.7 (trixie repo) — never broke |
| Syncthing | 1.30.0 | 1.30.0 (distro-agnostic repo) — never broke |
| MinIO (podman) | podman 3 | **podman 5** — pod survived both hops |
| RAID/XFS data | — | Untouched throughout, `[UUUU]` |
| Failed units | 0 (but resolved flapping) | 0 |
| Old kernels | 8 stale kernels accumulated since 2020 | Purged, single current kernel |

**Rollback artifact:** full pre-upgrade SD image at `/srv/dev-disk-by-uuid-…/os_upgrade_backup/2026-11-30/nas-sde-full-20261130.img.gz` (35 GB) + config backups in the same folder. Keep ~2–4 weeks, then delete to reclaim space.

**Recommended follow-ups (not executed):**
1. **Migrate OS off the SD card** to a small SSD — the SD card (11.5 MB/s, wear-prone) is now the system's weakest link; a perfect window since everything is freshly rebuilt.
2. Optional: install `openmediavault-md` plugin to restore the RAID page in the web UI (array is otherwise fully managed by kernel/mdadm + `mdmonitor`).
3. Watch drive ages: 3 of 4 array drives at ~87.6k hours — plan replacement cadence.
4. Consider re-adding wanted plugins from the OMV 8 repo (clamav, cputemp, etc. all have 8.x versions).

---

## 7. Appendix: sources
- OMV releases/EOL: docs.openmediavault.org (releases), openmediavault.org blog (8.7.1, Nov 2026), Wikipedia release history
- Debian LTS (bullseye to 31 Aug 2026): wiki.debian.org/LTS
- CVE data: security-tracker.debian.org (openssh, openssl, samba source pages; bullseye column removed post-EOL)
- Mirror availability: live curl tests against security.debian.org (404) and archive.debian.org (200)
- Community upgrade experience: corelab.tech OMV8 upgrade guide, r/OpenMediaVault upgrade thread, forum.openmediavault.org
