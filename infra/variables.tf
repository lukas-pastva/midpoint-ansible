variable "name" {
  description = "Name of the server; the firewall and the volume are named after it."
  type        = string
  default     = "midpoint-vm"
}

variable "server_type" {
  description = "Hetzner Cloud server type. midPoint with a 2 GB heap and PostgreSQL fit in 8 GB comfortably, in 4 GB barely."
  type        = string
  default     = "cx33"
}

variable "location" {
  description = "Hetzner Cloud location (fsn1, nbg1, hel1, ...). The volume is created in the same one."
  type        = string
  default     = "fsn1"
}

variable "image" {
  description = "Operating system image. The playbook is written for the RHEL family (Rocky, Alma) 9 and 10."
  type        = string
  default     = "rocky-10"
}

variable "ssh_key_name" {
  description = "Name of an SSH key that already exists in the Hetzner Cloud project. It becomes root's key."
  type        = string
}

variable "ssh_private_key_file" {
  description = "Path of the matching private key on the machine that runs Ansible. Written to the inventory; leave empty to rely on your SSH configuration."
  type        = string
  default     = ""
}

variable "ssh_from" {
  description = "Networks (CIDR) that may reach SSH. Nothing else is open from outside."
  type        = list(string)

  validation {
    condition     = length(var.ssh_from) > 0
    error_message = "Give at least one network, or nobody can reach the server."
  }
}

variable "midpoint_from" {
  description = "Networks (CIDR) that may reach midPoint on port 8080, for example a reverse proxy. Empty: reachable through an SSH tunnel only."
  type        = list(string)
  default     = []
}

variable "midpoint_port" {
  description = "Port opened for midpoint_from: 8080 is midPoint itself (plain HTTP), 8443 the TLS proxy of the playbook (midpoint_proxy_enabled)."
  type        = number
  default     = 8080
}

variable "volume_size" {
  description = "Size in GB of the data volume that carries the LVM volume group (midPoint home and PostgreSQL)."
  type        = number
  default     = 10
}

variable "ansible_vars" {
  description = "Variables for the playbook that belong to this one server, written to the inventory. Example: less memory for midPoint on a small server."
  type        = any
  default     = {}
}

variable "labels" {
  description = "Labels put on every resource."
  type        = map(string)
  default = {
    app = "midpoint"
    env = "test"
  }
}

variable "inventory_file" {
  description = "Where the inventory for Ansible is written. Empty: ansible/inventory.yml. Give another name for a second server (in a workspace of its own), so that it does not overwrite the first one's."
  type        = string
  default     = ""
}
