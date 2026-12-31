# NAS Ansible

Converges the OpenMediaVault NAS (nas.story-beta.ts.net) to declared state.

    cd ansible
    ansible-galaxy collection install -r requirements.yml
    ansible-playbook playbooks/site.yml            # converge
    ansible-playbook playbooks/site.yml --check --diff   # drift check

Secrets: copy `vault.example.yml` → `vault.yml`, fill in, `ansible-vault encrypt`.
Vault password: kept in the local macOS keychain (`security find-generic-password
-a chbutler -s ansible-vault-nas -w`), wired via `~/.config/nas-ansible/vault-pass.sh`.

Prerequisites (asserted, not installed): Debian 13, OMV 8.x, the md0 RAID5 array
with filesystem UUID b2ba6950-…, root SSH over the tailnet.
