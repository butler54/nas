# terraform/tailscale — tailnet control plane

Terraform slice for the **story-beta.ts.net** tailnet: the policy file (ACL)
and subnet-route enablement for the NAS. The host itself — `tailscaled`,
advertised routes, node registration — is Ansible's job. See
`ansible/docs/design.md`: *"Ansible owns the host; Terraform owns the tailnet
control plane only."*

## READ FIRST — ACL migration hazard

`tailscale_acl` maps to the tailnet's **entire** policy file and **overwrites
it on every apply**. This tailnet already has a live policy, so:

1. **Reconcile before you apply.** Compare `policy.json` against the live
   policy in the admin console (Access Controls). Anything present in the live
   policy but missing from `policy.json` will be **removed** by the first
   apply. If the live policy has content you want to keep, port it into
   `policy.json` first.
2. **Import the live policy** so Terraform adopts it instead of creating:
   ```sh
   terraform import tailscale_acl.default story-beta.ts.net
   ```
   The import ID is the tailnet (any ID works — the provider reads the live
   policy during import).
3. **Plan and review** the diff against `policy.json` before applying.

Without the import, `apply` fails with a `412 Overwrite Protected` error —
that guard is intentional. Its escape hatch,
`overwrite_existing_content = true`, **REPLACES the live policy with
`policy.json` unconditionally**. Do not set it unless that is exactly what you
want.

## Prerequisites

- Terraform >= 1.11.
- A Tailscale credential, provided **via environment variables — never
  committed to this repo**:
  - **API key** (admin console → Settings → Keys):
    ```sh
    export TF_VAR_tailscale_api_key=tskey-...
    ```
  - or an **OAuth client** (recommended; admin console → Settings → Trust
    credentials, scoped to this tailnet). Grant it scopes `policy_file` (plus
    its required companions `devices:core:read` and
    `devices:posture_attributes`), `devices:core:read` and `devices:routes`
    for the device lookup and route approval, and `dns` only if you enable the
    optional nameservers block in `main.tf`. Then:
    ```sh
    export TF_VAR_tailscale_oauth_client_id=...
    export TF_VAR_tailscale_oauth_client_secret=...
    ```

## State backend — MinIO on the NAS

State lives in the `tfstate` MinIO bucket served by the NAS itself
(`https://nas.story-beta.ts.net:9000`), key `tailnet/terraform.tfstate`.

**That bucket already holds state for other projects** (`network/`,
`unifi/`). Projects are isolated **only by key prefix** — never edit or delete
another project's key, and treat everything outside `tailnet/` as off-limits.

The backend block in `main.tf` contains only static config; the MinIO
credentials (root creds from the vault) come from the standard AWS environment
variables, which the S3 backend picks up automatically:

```sh
export AWS_ACCESS_KEY_ID=...     # MinIO root user
export AWS_SECRET_ACCESS_KEY=... # MinIO root password
```

No `-backend-config` flags are needed; `terraform init` reads the env.

## Bootstrap ordering

**Ansible converges the node first; Terraform runs second.**

1. `ansible-playbook playbooks/site.yml` — registers the NAS node (tagged
   `tag:nas`) and advertises the routes (`0.0.0.0/0`, `::/0`,
   `192.168.1.0/24`) from the node itself.
2. This slice — enables the advertised routes tailnet-side and applies the
   policy.

The device data source looks the node up by hostname `nas`; if the node is not
registered yet, plan fails with `could not find device with hostname="nas"`.
Advertised routes are a property of `tailscaled` on the node — they cannot be
managed from here. Terraform only *approves* (enables) them.

## Usage

```sh
cd terraform/tailscale
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
export TF_VAR_tailscale_api_key=...   # or the OAuth client pair

terraform init
terraform import tailscale_acl.default story-beta.ts.net   # READ FIRST above
terraform plan     # review the ACL diff carefully
terraform apply
```

## Notes

- **DNS is intentionally not managed.** The tailnet's DNS (MagicDNS,
  resolvers) is managed manually in the admin console. The
  `tailscale_dns_nameservers` resource is commented out in `main.tf`;
  uncommenting it makes Terraform the owner of the global nameserver list and
  overwrites the manual config.
- **Routes are approved twice, on purpose.** `autoApprovers` in `policy.json`
  auto-approves the advertised routes for `tag:nas` devices, and
  `tailscale_device_subnet_routes` enables the same routes explicitly. The
  provider requires the resource to list every route enabled via the console
  or autoApprovers, or it drifts — keep the two lists in sync with
  `tailscale_advertise_routes` in
  `ansible/inventory/group_vars/nas/main.yml`.
