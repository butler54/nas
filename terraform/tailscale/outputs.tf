output "nas_device_id" {
  description = "Stable node ID of the NAS device (used for subnet-route approval)."
  value       = data.tailscale_device.nas.node_id
}

output "nas_enabled_routes" {
  description = "Subnet routes enabled (approved) for the NAS device."
  value       = tailscale_device_subnet_routes.nas.routes
}
