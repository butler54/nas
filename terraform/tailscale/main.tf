// Tailnet control plane: policy file (ACL) + subnet-route enablement for the
// NAS. The host side (tailscaled, advertised routes, node registration) is
// owned by Ansible — see ansible/docs/design.md.

terraform {
  backend "s3" {
    bucket                      = "tfstate"
    key                         = "tailnet/terraform.tfstate"
    endpoint                    = "https://nas.story-beta.ts.net:9000"
    region                      = "us-east-1" // required by the backend; MinIO ignores it
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_metadata_api_check     = true
    use_path_style              = true

    // Credentials (MinIO root creds from the vault) come from the standard
    // AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY env vars — the backend reads
    // them directly. Never put them in this file.
  }
}

provider "tailscale" {
  tailnet = "story-beta.ts.net"

  // Auth: exactly one of these, passed via env (never committed):
  //   API key: TF_VAR_tailscale_api_key
  //   OAuth:   TF_VAR_tailscale_oauth_client_id + TF_VAR_tailscale_oauth_client_secret
  // (The provider also honours TAILSCALE_API_KEY / TAILSCALE_OAUTH_CLIENT_ID /
  // TAILSCALE_OAUTH_CLIENT_SECRET.)
  api_key             = var.tailscale_api_key
  oauth_client_id     = var.tailscale_oauth_client_id
  oauth_client_secret = var.tailscale_oauth_client_secret
}

variable "tailscale_api_key" {
  type        = string
  sensitive   = true
  default     = null
  description = "Tailscale API key. Env: TF_VAR_tailscale_api_key. Mutually exclusive with the OAuth client vars."
}

variable "tailscale_oauth_client_id" {
  type        = string
  default     = null
  description = "Tailscale OAuth client ID. Env: TF_VAR_tailscale_oauth_client_id."
}

variable "tailscale_oauth_client_secret" {
  type        = string
  sensitive   = true
  default     = null
  description = "Tailscale OAuth client secret. Env: TF_VAR_tailscale_oauth_client_secret."
}

// Optional global DNS nameservers. LEFT COMMENTED: this tailnet's DNS is
// managed manually in the admin console and uncommenting this would make
// Terraform the owner of the global nameserver list (clobbering the manual
// config). Uncomment only if you want that.
// resource "tailscale_dns_nameservers" "global" {
//   nameservers = ["1.1.1.1", "1.0.0.1"]
// }

// The NAS node must already be registered in the tailnet (Ansible converges it
// first — see README "Bootstrap ordering"). Lookup by short hostname.
data "tailscale_device" "nas" {
  hostname = "nas"
}

// MIGRATION HAZARD: this resource maps to the tailnet's ENTIRE policy file.
// Import the live policy before the first apply (see README "READ FIRST"),
// or apply will fail with a 412. The only bypass — overwrite_existing_content
// = true — REPLACES the live policy with policy.json.
resource "tailscale_acl" "default" {
  acl = file("${path.module}/policy.json")
}

// Enable (approve) the routes the NAS advertises. Must list every route that
// is enabled via autoApprovers or the admin console, or the resource drifts —
// keep in sync with autoApprovers.routes in policy.json.
resource "tailscale_device_subnet_routes" "nas" {
  device_id = data.tailscale_device.nas.node_id
  routes    = ["192.168.1.0/24", "0.0.0.0/0", "::/0"]
}
