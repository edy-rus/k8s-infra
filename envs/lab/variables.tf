variable "state_passphrase" {
  description = "Passphrase for state encryption (min 16 chars). Set TF_VAR_state_passphrase from your secret store."
  type        = string
  sensitive   = true
}

variable "libvirt_uri" {
  description = <<-EOT
    libvirt connection to the VM host. +sshcmd runs the system `ssh` (your
    agent, ~/.ssh/config, known_hosts) and virt-ssh-helper on the host, like
    virsh does. Not +ssh: that forwards the socket through sshd, which
    SELinux denies on Fedora (sshd_session_t -> virt_var_run_t).
    Set in terraform.tfvars, e.g. "qemu+sshcmd://<user>@<host>/system".
  EOT
  type        = string
}

variable "cluster_name" {
  type    = string
  default = "lab"
}

variable "talos_version" {
  description = "Talos OS version. Changing it upgrades every node in place."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version. Changing it runs Talos's upgrade-k8s."
  type        = string
}

variable "cluster_endpoint" {
  description = "Kubernetes API endpoint. Empty = first control plane's IP. Set a VIP or DNS name before adding more control planes."
  type        = string
  default     = ""
}

variable "secure_boot" {
  description = <<-EOT
    Use Talos SecureBoot images (signed UKI ISO + installer) and boot VMs with
    Secure Boot on, firmware starting in setup mode so the ISO can enroll the
    Image Factory keys on first boot. Switching it needs a node reinstall.
  EOT
  type        = bool
  default     = true
}

variable "extensions" {
  description = "Official Talos system extensions baked into the image."
  type        = list(string)
  default     = ["siderolabs/qemu-guest-agent"]
}

variable "nodes" {
  description = <<-EOT
    Every cluster node, keyed by hostname. platform = "libvirt" creates a VM on
    the libvirt host; any other value (e.g. "metal") means the machine already
    exists and is booted into Talos maintenance mode at `ip`.
    libvirt nodes get `ip` from the libvirt network's DHCP, which maps each
    fixed `mac` to its `ip`, so the ip must sit inside libvirt_network_cidr.
  EOT
  type = map(object({
    role         = string # controlplane | worker
    platform     = string # libvirt | metal
    ip           = string
    install_disk = optional(string, "/dev/vda")
    # Control planes only: also schedule workloads here (removes the
    # control-plane NoSchedule taint). Ignored for workers.
    allow_workloads = optional(bool, true)
    # libvirt only
    mac        = optional(string)
    vcpu       = optional(number, 2)
    memory_mib = optional(number, 4096)
    disk_gib   = optional(number, 40)
  }))

  validation {
    condition     = alltrue([for n in var.nodes : contains(["controlplane", "worker"], n.role)])
    error_message = "role must be controlplane or worker."
  }
  validation {
    condition     = alltrue([for n in var.nodes : n.platform != "libvirt" || n.mac != null])
    error_message = "libvirt nodes need a fixed mac (for the DHCP reservation)."
  }
  validation {
    condition     = alltrue([for n in var.nodes : n.platform != "libvirt" || cidrcontains(var.libvirt_network_cidr, n.ip)])
    error_message = "libvirt node IPs must be inside libvirt_network_cidr."
  }
  validation {
    condition     = length([for n in var.nodes : n if n.role == "controlplane"]) >= 1
    error_message = "At least one controlplane node is required."
  }
}

variable "libvirt_pool_path" {
  description = "Directory on the VM host for VM disks. Keep it on SSD (etcd hates slow fsync)."
  type        = string
  default     = "/var/lib/libvirt/talos"
}

variable "libvirt_network_name" {
  description = "libvirt network the VMs are attached to. Created and owned by this project."
  type        = string
  default     = "talos"
}

variable "libvirt_network_cidr" {
  description = <<-EOT
    Subnet of the VM network. The host is .1 and the gateway for the VMs. It
    never appears on any site LAN, so it is the same wherever the host runs.
    The host advertises it as a Tailscale subnet route (chibang:
    tailscale-init.service), so change both together.
  EOT
  type        = string
  default     = "172.30.68.0/24"
}

variable "gitops_repo" {
  description = "Git repo Argo CD watches for this cluster's applications."
  type        = string
  default     = "https://github.com/edy-rus/k8s-gitops.git"
}

variable "gitops_raw_url" {
  description = "Raw file URL of the gitops repo at the branch Argo CD follows, used to read the Argo CD values."
  type        = string
  default     = "https://raw.githubusercontent.com/edy-rus/k8s-gitops/main"
}

variable "argocd_chart_version" {
  description = "argo-cd chart for the first install only. Later upgrades happen in the gitops repo."
  type        = string
  default     = "10.19.1"
}

variable "argocd_apps_chart_version" {
  description = "argocd-apps chart that creates the root application."
  type        = string
  default     = "2.0.10"
}
