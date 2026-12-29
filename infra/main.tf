data "hcloud_ssh_key" "admin" {
  name = var.ssh_key_name
}

# Only SSH is reachable from outside, and only from the networks named in ssh_from.
# midPoint stays closed unless midpoint_from names somebody.
resource "hcloud_firewall" "this" {
  name   = var.name
  labels = var.labels

  rule {
    description = "SSH"
    direction   = "in"
    protocol    = "tcp"
    port        = "22"
    source_ips  = var.ssh_from
  }

  rule {
    description = "ping"
    direction   = "in"
    protocol    = "icmp"
    source_ips  = var.ssh_from
  }

  dynamic "rule" {
    for_each = length(var.midpoint_from) > 0 ? [1] : []
    content {
      description = "midPoint"
      direction   = "in"
      protocol    = "tcp"
      port        = tostring(var.midpoint_port)
      source_ips  = var.midpoint_from
    }
  }
}

resource "hcloud_server" "this" {
  name         = var.name
  server_type  = var.server_type
  location     = var.location
  image        = var.image
  ssh_keys     = [data.hcloud_ssh_key.admin.id]
  firewall_ids = [hcloud_firewall.this.id]
  labels       = var.labels

  public_net {
    ipv4_enabled = true
    ipv6_enabled = true
  }

  lifecycle {
    # a key or an image changed later must not replace a server that holds data
    ignore_changes = [ssh_keys, image]
  }
}

# A separate disk for everything that grows. It is left unformatted on purpose: the playbook
# puts LVM on it, so that logs and database get file systems of their own.
resource "hcloud_volume" "data" {
  name     = "${var.name}-data"
  size     = var.volume_size
  location = var.location
  labels   = var.labels
}

resource "hcloud_volume_attachment" "data" {
  volume_id = hcloud_volume.data.id
  server_id = hcloud_server.this.id
  automount = false
}

# The inventory for Ansible, so that nobody copies addresses by hand. Not committed.
resource "local_file" "inventory" {
  filename        = var.inventory_file != "" ? var.inventory_file : "${path.module}/../ansible/inventory.yml"
  file_permission = "0600"
  content = yamlencode({
    midpoint = {
      hosts = {
        (var.name) = merge(
          {
            ansible_host         = hcloud_server.this.ipv4_address
            ansible_user         = "root"
            midpoint_data_device = hcloud_volume.data.linux_device
          },
          var.ssh_private_key_file == "" ? {} : { ansible_ssh_private_key_file = var.ssh_private_key_file },
          var.ansible_vars
        )
      }
    }
  })

  depends_on = [hcloud_volume_attachment.data]
}
