# Idempotence report — ansible/ site.yml

Date: 31 Dec 2026 (AEDT) · Host: nas (nas.story-beta.ts.net) · Ansible core 2.22.1

## Run 1 — first converge (captures reality)
nas                        : ok=110  changed=7    unreachable=0    failed=0    skipped=37   rescued=0    ignored=0   

Notable converged changes (7): legacy apt .list files removed and replaced by
deb822 .sources (tailscale, syncthing); artis3n state files; syncthing-gui-cert
path/service units installed (GUI exposure change); systemd daemon-reloads.

Issues found and fixed live during the converge (each a commit on main):
1. group_vars/nas never loaded for a HOST-named inventory entry → host_vars
2. legacy .list + new .sources = apt conflicting-Signed-By (review predicted)
3. minio data-dir assert: OMV shared folders are root:users 2775 (group-writable)
4. ansible-core 2.22 getent returns under ansible_facts; uid at index [1]
5. read-only probes (tailscale status, getent, syncthing uri) needed check_mode: false

## Run 2 — the proof
nas                        : ok=107  changed=0    unreachable=0    failed=0    skipped=37   rescued=0    ignored=0   

## Run 3 — check mode with diff
nas                        : ok=99   changed=0    unreachable=0    failed=0    skipped=45   rescued=0    ignored=0   

## Post-converge live verification
- tls-cert-verify: ALL CHECKS PASSED (39/39)
- services active: syncthing@syncthing, pod-minio, container-minio-app, tailscaled, omv-engined, smbd, nfs-server, prometheus-node-exporter
- syncthing GUI: https://100.102.229.31:8384 → 200 (tailnet-only bind + TLS, converged)
- minio health https://nas.story-beta.ts.net:9000 → 200
- OMV UI https://nas.story-beta.ts.net/ → 200 (301 from :80)
- tailscale BackendState: Running
