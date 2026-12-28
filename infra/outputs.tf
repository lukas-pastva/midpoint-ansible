output "ipv4" {
  description = "Public IPv4 address of the server."
  value       = hcloud_server.this.ipv4_address
}

output "ipv6" {
  description = "Public IPv6 address of the server."
  value       = hcloud_server.this.ipv6_address
}

output "data_device" {
  description = "Device of the data volume as the server sees it."
  value       = hcloud_volume.data.linux_device
}

output "ssh" {
  description = "How to open midPoint through an SSH tunnel: run this, then browse to http://localhost:8080/midpoint."
  value       = "ssh -L 8080:localhost:8080 root@${hcloud_server.this.ipv4_address}"
}
