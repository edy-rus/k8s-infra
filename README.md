# k8s-infra

k8s-infra builds my Talos Linux Kubernetes clusters with OpenTofu. One `tofu apply` creates the virtual machines, installs Talos on them, starts Kubernetes, waits until the cluster is healthy, then installs Argo CD and points it at [k8s-gitops](https://github.com/edy-rus/k8s-gitops). The `lab` cluster runs as VMs on [chibang](https://github.com/edy-rus/chibang), my home server.

The one idea to hold on to: **the cluster is described, not assembled.** Every node, version and setting is in this repo. Changing a version number and applying it upgrades the cluster, and a broken node can be wiped and rebuilt from the same code.

This repo stops at "the cluster is up and Argo CD is installed". Everything that runs on the cluster, including Argo CD's own upgrades, lives in [k8s-gitops](https://github.com/edy-rus/k8s-gitops). For the story of why Kubernetes runs in VMs instead of on the server itself, see the write-up [Chibang - A GitOps-Managed Home Server for Kubernetes](https://edy.tarbide.com/projects/gitops-managed-home-server/).

```mermaid
flowchart TB
    factory["<b>Image Factory</b><br/>one Talos image<br/>with the extensions"]
    vms["<b>Machines</b><br/>libvirt VMs created,<br/>metal booted by hand"]
    talos["<b>Talos config</b><br/>applied to each node,<br/>installs to disk"]
    k8s["<b>Kubernetes</b><br/>etcd bootstrapped,<br/>wait until healthy"]
    out["<b>Credentials</b><br/>talosconfig and<br/>kubeconfig"]
    argo["<b>Argo CD</b><br/>installed once,<br/>then k8s-gitops"]

    factory --> vms --> talos --> k8s --> out --> argo
```

Each box is one layer in `envs/<env>/main.tf`, and each layer depends on the one before it.

## The Foundations

| Piece | What it is | What it gives this repo |
|---|---|---|
| **Talos Linux** | An OS that only runs Kubernetes. No shell and no SSH, everything is an API call | Nodes that cannot drift by hand, configured from one YAML document per node |
| **Image Factory** | Sidero's service that builds Talos images with chosen extensions | The ISO and installer image, both from the same recipe (a "schematic") |
| **OpenTofu** | The open-source fork of Terraform | Declares VMs and Talos config together, with encrypted state |
| **libvirt provider** | Talks to libvirt on the VM host over SSH | Creates the disk pool, disks and VMs |
| **Talos provider** | Talks to the Talos API on each node | Generates secrets and config, applies them, bootstraps and upgrades the cluster |
| **Helm provider** | Installs Helm charts into the new cluster | The first Argo CD install and the root application |

## The Repo, File by File

```
modules/
  libvirt-vm/          VMs on a libvirt host: disk pool, ISO, disks, UEFI/Secure Boot
  talos-cluster/       generates the cluster secrets (kept only in state), then Talos config,
                       install, bootstrap, upgrades, health and kubeconfig
    templates/node.yaml.tftpl   per-node identity (install disk, hostname, taints)
  argocd-bootstrap/    installs Argo CD once and creates the root application
envs/
  lab/                 cluster "lab": VMs on one libvirt host
    main.tf            the four layers, wired together
    variables.tf       every setting, with its default and validation
    terraform.tfvars.example   template for terraform.tfvars (host, versions, nodes)
    versions.tf        provider versions and state encryption
    outputs.tf         ISO URL, talosconfig, kubeconfig
    patches/           Talos config for all nodes, control planes or workers
    reset.sh           wipe one node back to a fresh install
  prod/                (planned) bare metal and a cloud VPS
```

### Environments

Each folder in `envs/` is its own OpenTofu project with its own settings, patches, encrypted state and cluster secrets. A mistake in `lab` cannot touch `prod`. A change is tried in `lab` first, then made the same way in `prod`.

### Nodes

`terraform.tfvars` holds this cluster's libvirt host, versions and nodes. It is gitignored, because it names my real hosts. Copy `terraform.tfvars.example` to start one.

Every node is one entry in its `nodes` map, keyed by its hostname:

| Field | Meaning |
|---|---|
| `role` | `controlplane` or `worker` |
| `platform` | `libvirt` creates a VM. `metal` means the machine is already booted from the ISO and waiting at `ip` |
| `ip` | libvirt: an address inside `libvirt_network_cidr`, handed out by the VM network's DHCP. metal: wherever the machine waits |
| `mac` | libvirt only. Fixed, so the VM network's DHCP gives it the same `ip` every time |
| `install_disk` | Where Talos installs (default `/dev/vda`) |
| `allow_workloads` | Control planes only. `true` (default) lets apps run there too |
| `vcpu`, `memory_mib`, `disk_gib` | libvirt only. VM size |

A VM and a bare-metal machine get exactly the same Talos config. The only difference is whether OpenTofu creates the machine.

### Network

The VMs never sit on the network of the site the host is at. The libvirt module creates a routed libvirt network (`talos`, `172.30.68.0/24` by default) on the VM host:

- The host is `.1` and the gateway. It masquerades what the VMs send to the internet.
- Its DHCP hands out only the fixed `mac` to `ip` pairs from `nodes`, so a VM always gets the same address and no router has to know about it.
- The host advertises the subnet over Tailscale, so `tofu`, `talosctl` and `kubectl` reach the nodes at the same addresses from anywhere.
- It is routed, not NAT, because libvirt's NAT mode rejects new connections from outside, and the nodes have to be reachable over the tailnet.

So the same `terraform.tfvars` works wherever the host runs, as a physical machine or as a VM itself. `cluster_endpoint` is set explicitly for the same reason: it is in every node's config and certificates, so changing it means rebuilding the cluster.

A `metal` node sits on a real LAN, not on this network. Mixing the two needs a route between them and is not set up yet.

## How a Node Comes Up

1. **Image.** The schematic (the list of extensions) is sent to the Image Factory, which returns a matching ISO and installer image. A new Talos version or extension list means a new image.
2. **VM.** The libvirt module creates the VM network, a disk pool, uploads the ISO, and creates each VM with an empty disk and the ISO attached. The boot order is disk first, so an empty disk falls through to the ISO.
3. **Maintenance mode.** The ISO boots Talos into maintenance mode. It gets its IP from the VM network's DHCP and waits for a config.
4. **Config.** The Talos module generates the cluster secrets once, builds each node's config (base config, then the `patches/` files, then the per-node template), and applies it to the node's IP.
5. **Install.** Talos installs itself to the disk using the installer image and reboots. From now on the disk boots and the ISO is ignored.
6. **Bootstrap.** etcd is started once, on the first control plane by name.
7. **Health.** `apply` waits until Kubernetes reports healthy, then writes out the kubeconfig. If `apply` finishes, the cluster works.
8. **Argo CD.** The Helm provider installs Argo CD and a root application that syncs `clusters/<env>/` from k8s-gitops. Argo CD then adopts its own install, so OpenTofu ignores that release from here on.

## Secure Boot

With `secure_boot = true` (the default), nodes use the Secure Boot versions of the ISO and installer, and the VMs boot with Secure Boot on.

- The VM firmware starts with Secure Boot on and **no keys enrolled** (setup mode). On first boot the Talos ISO enrolls the Image Factory's keys. From then on, only Talos images signed with those keys boot.
- Each VM is created with a fresh copy of the firmware variables, so old keys from an earlier VM cannot leak in.
- Never let libvirt pick its default firmware with Microsoft's keys. It rejects Talos images.
- If the boot menu stops at "Enroll Secure Boot keys", pick it once in the VM console.
- Turning Secure Boot on or off means reinstalling the node.
- **Any change to a VM wipes its enrolled keys.** When the libvirt provider updates a VM in place (more CPU or memory, for example), it recreates the firmware's variable store from the empty template. The node still boots, but in setup mode, so Talos reports Secure Boot as off. Only the ISO enrolls keys, and only on an empty disk, so the fix is `reset.sh` for that node. Plan VM changes as a reset, and check afterwards with `talosctl -n <ip> get securitystate`.

## Using It

Requirements:

- **OpenTofu 1.10 or later.** State encryption only exists in OpenTofu.
- **SSH to the libvirt host without a prompt.** The provider uses `qemu+sshcmd://`, which runs your own `ssh` command in the background, so it cannot ask for a key passphrase. Either load the key into an ssh-agent, or share one connection (below). Not `qemu+ssh://`, because SELinux on Fedora blocks sshd from forwarding libvirt's socket.
- **libvirt access without a password prompt** for the SSH user (a polkit rule for `org.libvirt.unix.manage`, or the `libvirt` group). chibang ships this rule in its image.
- **A route to the VM network.** The libvirt host advertises `libvirt_network_cidr` as a Tailscale subnet route (chibang does this in its image). Approve it once in the Tailscale admin console, and on a Linux client run `sudo tailscale set --accept-routes` once.
- **A state passphrase** per environment (16 characters or more), kept in your password store.

If your key has a passphrase and you do not run an agent, let ssh share one connection. In `~/.ssh/config`:

```
Host <libvirt-host>
    ControlMaster auto
    ControlPath ~/.ssh/cm-%C
    ControlPersist 10m
```

Then log in once (`ssh <libvirt-host> true`) before running `tofu`, and it reuses that connection. The host name must be the same one used in `libvirt_uri`.

Create or update the cluster:

```sh
cd envs/lab
cp terraform.tfvars.example terraform.tfvars   # first time only, then fill it in
export TF_VAR_state_passphrase="$(pass <your-entry>)"
tofu init
tofu plan -out tfplan
tofu apply tfplan    # finishes only when Kubernetes is healthy
```

Merge the admin credentials into your home configs instead of writing them into the repo:

```sh
tofu output -raw talosconfig > /tmp/talosconfig
talosctl config merge /tmp/talosconfig && rm /tmp/talosconfig   # context "lab"
talosctl -n <cp-ip> kubeconfig                                   # merges admin@lab
talosctl -n <cp-ip> dashboard
kubectl get nodes
```

## Day 2 - Changing the Cluster

Getting the cluster running is Day 1. Day 2 is everything after that: upgrades, new nodes, drift and repairs. Here each of those is a change to `terraform.tfvars` followed by `tofu apply`.

| To do this | Change | What happens |
|---|---|---|
| Upgrade Talos | `talos_version` | Each node is upgraded in place to the new installer image |
| Upgrade Kubernetes | `kubernetes_version` | Talos runs its Kubernetes upgrade across the cluster |
| Add an extension | `extensions` | New schematic, new image, nodes upgrade onto it |
| Add a node | a new entry in `nodes` | A VM is created and joins the cluster |
| Resize a VM | `vcpu`, `memory_mib` | The VM is updated in place, which **turns Secure Boot off**. Run `reset.sh` for that node afterwards |
| Keep apps off a control plane | `allow_workloads = false` | The control plane keeps its default "no apps here" taint |
| Check for drift | nothing, run `tofu plan` | Shows any node whose config no longer matches the repo |

### Wiping a Node

`envs/lab/reset.sh [node]` puts a node back to a fresh install while keeping the cluster secrets, so your existing talosconfig and kubeconfig keep working. It replaces exactly six things: the VM (fresh firmware, so Secure Boot keys enroll again from the ISO), its disk, its Talos config, the etcd bootstrap, and the two Argo CD releases. A new etcd is an empty cluster, so Argo CD has to be installed again, and it then syncs everything back from k8s-gitops. Check the plan shows those six replacements, and never the machine secrets, before typing `yes`.

This is also the way to get Secure Boot back after any change to a VM (see Secure Boot).

## State and Secrets

Each environment keeps its own `terraform.tfstate`. It is local, gitignored and encrypted with AES-GCM, using a key derived from the passphrase. Plans are encrypted too.

The state holds the cluster's certificate authority and admin credentials, so it is the most important file here:

- **Back up the state.** Losing it means losing admin access to the cluster.
- **Back up the passphrase.** Without it the state cannot be read.
- `talosconfig` and `kubeconfig` are gitignored. Regenerate them with the commands above whenever you need them.

## Things to Take Into Account

- **Talos 1.14 config is split into documents** (`UnattendedInstallConfig`, `HostnameConfig`, `KubeNodeConfig` and so on), not the old `machine.install` fields. Patches in `patches/` must target those documents. Patch files with only comments are skipped.
- **Set a stable API address before adding control planes.** `cluster_endpoint` defaults to the first control plane's IP. With several control planes it should be a shared virtual IP or a DNS name.
- **Keep VM disks on SSD.** The disk pool defaults to `/var/lib/libvirt/talos` on the host. etcd is sensitive to slow disk writes.
- **Nodes are not drained before upgrades yet.** Draining needs a kubeconfig, which does not exist until after the upgrade step, and a single node has nowhere to drain to. This comes back with three nodes.
- **The ISO stays attached.** It only matters when a disk is empty, because the disk boots first.
