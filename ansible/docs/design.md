# NAS Configuration as Code — design summary

Full research and decision rationale: see the conversation/assessment report (§10).
Key decisions:

- **Ansible owns the host; Terraform owns the tailnet control plane only.**
- **No authored Salt**: OMV is driven via its own CLI (`omv-confdbadm read` for
  state, `omv-rpc` for writes so dirty-marking works, `Config applyChanges` /
  `omv-salt deploy run <module>` as the vendor's apply mechanism).
- **Live converge only**: playbooks ASSERT Debian 13 / OMV 8.x / the mdadm
  array exist (fail loudly on a bare box). Bare-metal rebuild is a documented
  runbook, not automation.
- **Secrets**: ansible-vault encrypted `inventory/group_vars/nas/vault.yml`,
  password in the local macOS keychain (`ansible-vault-nas`; script at
  `~/.config/nas-ansible/vault-pass.sh`). Nothing plaintext is ever committed.
- **Roles**: common (apt/repos/packages/users/ssh) → storage (assert RAID+XFS)
  → omv (config DB objects) → tailscale (node registration + prefs) → tls
  (installs the existing `tls/` module) → minio (podman units + buckets) →
  node_exporter (package + smartmon textfile) → syncthing (REST-API config).
- **MinIO image**: pinned to Chainguard cgr.dev/chainguard/minio
  RELEASE.2026-12-21 digest (minio/minio upstream images no longer exist —
  repo archived Apr 2026, Docker Hub repo deleted Sep 2026).
- **MinIO units, not quadlet (ADR)**: the `minio` role renders the pod +
  container systemd units itself (Type=forking, podman-generate-systemd
  shape), with TLS baked into the container unit's ExecStart
  (`-v /etc/tailscale-certs/minio:/certs:ro` + `--certs-dir /certs`) —
  exactly the arguments `tls/patch-minio-unit.sh` idempotently enforces,
  so the weekly tls renewal's re-patch stays a permanent no-op. A quadlet
  was rejected: the proven self-repair patcher would fight the role over
  a file it no longer targets. The container unit `BindsTo` the pod unit
  (not the reverse), so both units are enabled and started explicitly;
  the container unit renders 0640 root:root (its ExecStart embeds the
  vault credentials), the credential-free pod unit 0644.
- **Terraform**: `terraform/tailscale/` — official provider, ACL/DNS/auth-key/
  route-enablement; state backend = MinIO `tfstate` bucket (S3 endpoint
  https://nas.story-beta.ts.net:9000), credentials from env, never in repo.

## Idempotence demonstration
1. `ansible-playbook playbooks/site.yml` (first converge captures reality)
2. second run must report `changed=0`
3. `--check --diff` must be empty
4. replay recorded in docs/idempotence-report.md
