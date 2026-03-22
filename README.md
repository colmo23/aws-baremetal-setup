# KVM VM Setup — AWS Bare Metal / Rocky Linux 8

Provisions N KVM virtual machines on an AWS bare metal instance running Rocky Linux 8.

## Requirements

- AWS bare metal instance (`.metal` type — see [supported instances](#supported-instance-types))
- Rocky Linux 8 on the host
- Root / sudo access
- An SSH public key (`~/.ssh/id_rsa.pub` by default)
- ≥100GB available disk (root EBS volume or a separate attached EBS volume)

## Quick Start

```bash
sudo ./setup-kvm-vms.sh                      # 3 VMs, NAT networking
sudo ./setup-kvm-vms.sh -n 5 -c 4 -r 4096   # 5 VMs, 4 vCPUs, 4GB RAM each
sudo ./setup-kvm-vms.sh -m ovs               # 3 VMs, all traffic through OVS on host
sudo ./setup-kvm-vms.sh -m ovs-middlebox     # sender/middlebox/receiver topology
sudo ./setup-kvm-vms.sh -n 1 --no-install    # 1 VM, skip package installation
```

After provisioning, the script prints a summary table with VM IPs and SSH commands.

## Options

| Flag | Default | Description |
|---|---|---|
| `-n COUNT` | `3` | Number of VMs to create |
| `-p PREFIX` | `rocky8` | VM name prefix (VMs named `prefix-01`, `prefix-02`, …) |
| `-c CPUS` | `2` | vCPUs per VM |
| `-r RAM_MB` | `2048` | RAM in MiB per VM |
| `-d DISK_GB` | `20` | Disk size in GiB per VM |
| `-k SSH_KEY` | `~/.ssh/id_rsa.pub` | Path to SSH public key injected into VMs |
| `-u USER` | `rocky` | Guest OS username to create |
| `-m MODE` | `nat` | Network mode: `nat`, `bridge`, `ovs`, or `ovs-middlebox` |
| `-i DIR` | `/var/lib/libvirt/images` | Directory for VM disk images |
| `--no-install` | — | Skip `dnf` package installation |
| `--skip-checksum` | — | Skip Rocky base image checksum verification |

## Networking

### Option 1: NAT (default)

```
Internet → AWS ENI (host IP) → iptables NAT → virbr0 (192.168.122.1) → VMs
```

VMs share the host's public IP for outbound traffic. They cannot be reached directly from outside the host without explicit port-forwarding rules. libvirt's built-in `dnsmasq` assigns IPs from `192.168.122.100–254` via DHCP.

- No AWS configuration required
- Best for: internal clusters, build/CI farms, anything that only needs outbound internet

Enable with: `-m nat` (or omit `-m`, it is the default)

---

### Option 2: Macvtap

```
Internet → AWS ENI → macvtap (each VM gets its own MAC) → VM
```

Each VM gets its own MAC address and IP on the VPC subnet, making it routable within the VPC without a bridge. The kernel handles the switching directly.

**Caveats:**
- VMs cannot communicate with the host directly (macvtap limitation). If you need host↔VM communication, add a second host-only interface to each VM.
- Requires disabling source/dest check on the host ENI (see below).

IP allocation: VPC DHCP assigns IPs automatically, or set static IPs in cloud-init `user-data`.

Best for: VMs that need to be reachable from other VPC hosts but where host↔VM communication is not required.

---

### Option 3: Linux Bridge

```
Internet → AWS ENI → br0 (host enslaved to bridge) → VMs
```

The host's primary network interface is enslaved to a Linux bridge (`br0`). VMs connect to the bridge and appear as full peers on the VPC subnet alongside the host. Host and VMs communicate freely.

Setup requires:
1. `nmcli` to create `br0` and enslave the primary interface (handled by the script with `-m bridge`)
2. Disabling source/dest check on the host ENI:
   ```bash
   aws ec2 modify-network-interface-attribute \
       --network-interface-id <eni-id> \
       --no-source-dest-check
   ```
   The instance must have an IAM role with `ec2:ModifyNetworkInterfaceAttribute` permission, or run the command manually from another machine.

IP allocation: VPC DHCP, or static IPs in cloud-init `user-data`.

Best for: VMs that need full network peer status with the host and other VPC instances.

Enable with: `-m bridge`

---

### Option 4: OVS Host Bridge (`-m ovs`)

```
Internet → AWS ENI → iptables NAT → ovsbr0 (OVS) → VMs
```

An Open vSwitch bridge (`ovsbr0`) replaces libvirt's default bridge. All VM tap interfaces are added as OVS ports, so every packet between VMs or between a VM and the host passes through the OVS datapath and can be matched and acted on by flow rules.

A management port (`ovsbr0-mgmt`) is added as an internal OVS port with IP `192.168.123.1/24`. `dnsmasq` serves DHCP on that subnet and `iptables` provides NAT for outbound internet access.

- No AWS configuration required
- GTP/UDP traffic between VMs can be dropped, mirrored, or rewritten via `ovs-ofctl`
- Best for: testing OVS flow rules for GTP filtering without a separate middlebox appliance

Enable with: `-m ovs`

After provisioning the script prints example flow commands. Key commands:

```bash
# View ports and topology
ovs-vsctl show

# List active flows
ovs-ofctl dump-flows ovsbr0

# Drop all GTP-U (UDP/2152) traffic
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2152,actions=drop'

# Drop GTP-C (UDP/2123) control plane
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2123,actions=drop'

# Mirror GTP-U to a monitoring port (port number from ovs-vsctl show)
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2152,actions=output:<monitor_port>,normal'

# Match on GTP TEID (requires OVS 2.13+ with GTP tunnel extension)
ovs-ofctl add-flow ovsbr0 'tun_id=<teid>,actions=drop'

# Remove a flow rule
ovs-ofctl del-flows ovsbr0 'udp,tp_dst=2152'
```

---

### Option 5: OVS Middlebox Topology (`-m ovs-middlebox`)

```
[sender]─eth1──[ovs-left]──eth1─[middlebox VM]─eth2──[ovs-right]──eth1─[receiver]
  eth0─[NAT]                         eth0─[NAT]                       eth0─[NAT]
```

Creates exactly three VMs with fixed roles. The host runs two isolated OVS bridges as the data plane segments. The middlebox VM sits between them and can run OVS internally (acting as a VNF/UPF), or simply forward traffic while the host-level OVS bridges apply filtering.

All three VMs also have an `eth0` management interface on the NAT network for SSH access.

**Data plane IP addressing (static, set via cloud-init):**

| VM | Interface | IP |
|---|---|---|
| sender | eth1 | `10.0.1.1/24` |
| middlebox | eth1 | `10.0.1.2/24` |
| middlebox | eth2 | `10.0.2.1/24` |
| receiver | eth1 | `10.0.2.2/24` |

Enable with: `-m ovs-middlebox`

This is the most realistic topology for testing OVS as a network appliance (e.g. a UPF transparently filtering GTP between a gNB-side segment and a core-side segment). Flow rules can be applied independently on `ovs-left` and `ovs-right`:

```bash
# Filter GTP on the left segment (between sender and middlebox)
ovs-ofctl add-flow ovs-left 'udp,tp_dst=2152,actions=drop'

# Pass everything on the right segment
ovs-ofctl add-flow ovs-right 'actions=normal'

# GTP-specific notes:
# GTP-U: UDP/2152  (user plane — carries IP packets)
# GTP-C: UDP/2123  (control plane — session management)
# Inner packet matching requires OVS-DPDK or a userspace path;
# the kernel datapath matches on outer headers only.
```

---

### Option 6: Host-only (isolated)

```
VMs ←→ virbr1 (192.168.100.0/24) ←→ Host only
```

A separate isolated libvirt network with no route to the internet. VMs can only communicate with each other and the host. Define an additional libvirt network manually:

```bash
virsh net-define isolated-net.xml
virsh net-start isolated
virsh net-autostart isolated
```

Best for: isolated test clusters, private services only the host needs to reach.

---

### Networking Comparison

| Mode | VMs reach internet | VMs reachable from VPC | Host↔VM | OVS filtering | AWS config needed |
|---|---|---|---|---|---|
| NAT | Yes (via host IP) | No (without port forwarding) | Yes | No | None |
| Macvtap | Yes | Yes | No | No | Disable src/dst check |
| Linux Bridge | Yes | Yes | Yes | No | Disable src/dst check + IAM |
| OVS host (`ovs`) | Yes (via NAT) | No | Yes | Yes — all VM traffic | None |
| OVS middlebox | Yes (mgmt only) | No | Yes | Yes — per segment | None |
| Host-only | No | No | Yes | No | None |

---

## IP Allocation

| Method | How | Best for |
|---|---|---|
| **libvirt DHCP** | dnsmasq auto-assigns from a pool | NAT/host-only; IPs in `/var/lib/libvirt/dnsmasq/default.leases` |
| **libvirt static DHCP** | Pin a MAC→IP in the libvirt network XML | Predictable IPs without changing the VM |
| **cloud-init static** | Set IP in `user-data` network config | Fully reproducible; IP baked into VM config |
| **VPC DHCP** | AWS assigns from your subnet CIDR | Bridge/macvtap modes |
| **Secondary ENIs** | Attach extra ENIs to the host, pass through to VMs | VMs that need dedicated Elastic IPs |

### Pinning IPs with libvirt static DHCP (NAT mode)

Reserve a fixed IP for a VM by MAC address — no changes inside the VM required:

```bash
# Get the VM's MAC address
virsh domiflist rocky8-01

# Add a static DHCP reservation
virsh net-update default add ip-dhcp-host \
    "<host mac='52:54:00:xx:xx:xx' name='rocky8-01' ip='192.168.122.10'/>" \
    --live --config
```

The VM will always receive the same IP on every boot.

### Static IPs via cloud-init (bridge/macvtap modes)

Add a `network` section to the `user-data` cloud-config:

```yaml
#cloud-config
network:
  version: 2
  ethernets:
    eth0:
      addresses: [10.0.1.50/24]
      gateway4: 10.0.1.1
      nameservers:
        addresses: [10.0.0.2]  # VPC DNS resolver
```

---

## Supported Instance Types

KVM requires hardware virtualisation extensions exposed to the OS. On AWS this is only available on bare metal instance types:

| Family | Types | Notes |
|---|---|---|
| Compute | `c5.metal`, `c5n.metal`, `c6i.metal`, `c6a.metal` | |
| General | `m5.metal`, `m5n.metal`, `m6i.metal` | |
| Memory | `r5.metal`, `r6i.metal` | Good for RAM-heavy VMs |
| Graviton | `c6g.metal`, `m6g.metal`, `r6g.metal` | aarch64; script auto-detects |

The script checks `/dev/kvm` at startup and aborts if it is not present.

## Disk Space

Each VM uses a thin-provisioned qcow2 overlay backed by a single shared base image (~1.5GB). Actual disk usage grows as VMs write data, up to the configured `DISK_GB` limit per VM.

Minimum recommended EBS volume size: `(VM_COUNT × DISK_GB) + 15GB` for the base image and overhead.

To use a separately mounted EBS volume:

```bash
sudo ./setup-kvm-vms.sh -i /mnt/data/libvirt/images
```

## Accessing VMs

```bash
# SSH (once cloud-init completes, ~60s after boot)
ssh rocky@<vm-ip>

# Serial console (useful before network is up)
virsh console rocky8-01    # Ctrl+] to exit

# List all VMs and their state
virsh list --all

# Check a VM's IP from DHCP leases (NAT mode)
virsh domiflist rocky8-01
grep <mac> /var/lib/libvirt/dnsmasq/default.leases

# OVS mode: leases are in a separate file
grep <mac> /var/lib/libvirt/dnsmasq/ovsbr0.leases
```

## OVS GTP Testing

### Quick reference — GTP protocol ports

| Protocol | UDP port | Purpose |
|---|---|---|
| GTP-U | 2152 | User plane — encapsulates IP packets |
| GTP-C (GTPv1) | 2123 | Control plane (PDP context, session setup) |
| GTP-C (GTPv2) | 2123 | Control plane (S11, S5/S8 interfaces) |

### Applying flow rules (ovs / ovs-middlebox modes)

```bash
# View OVS topology
ovs-vsctl show

# Dump all active flows on a bridge
ovs-ofctl dump-flows ovsbr0

# Drop all GTP-U between VMs
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2152,actions=drop'

# Drop GTP-C (affects session setup — use with care in tests)
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2123,actions=drop'

# Allow GTP-U from one sender IP only, drop from all others
ovs-ofctl add-flow ovsbr0 'udp,nw_src=10.0.1.1,tp_dst=2152,priority=100,actions=normal'
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2152,priority=10,actions=drop'

# Mirror GTP-U to a monitoring VM (get port number from ovs-vsctl show)
ovs-ofctl add-flow ovsbr0 'udp,tp_dst=2152,actions=output:<monitor_port>,normal'

# Remove a specific flow
ovs-ofctl del-flows ovsbr0 'udp,tp_dst=2152'

# Flush all non-default flows
ovs-ofctl del-flows ovsbr0
```

### TEID matching (OVS 2.13+)

GTP Tunnel Endpoint Identifiers (TEIDs) identify individual bearers/PDU sessions. OVS 2.13+ can match on them when using GTP tunnel ports:

```bash
# Add a GTP tunnel port (maps GTP-U to an OVS tunnel interface)
ovs-vsctl add-port ovsbr0 gtp0 -- set Interface gtp0 type=gtpu options:remote_ip=flow

# Drop traffic for a specific TEID
ovs-ofctl add-flow ovsbr0 'in_port=gtp0,tun_id=<teid>,actions=drop'
```

> **Note:** The kernel OVS datapath matches on outer (GTP) headers only. Matching on the inner encapsulated IP packet requires OVS-DPDK (userspace datapath) or explicit GTP decapsulation in the pipeline.

## Destroying VMs

```bash
# Stop and undefine a single VM, remove its disk
VM=rocky8-01
virsh destroy $VM
virsh undefine $VM
rm /var/lib/libvirt/images/${VM}.qcow2

# Remove all VMs created by this script (adjust prefix as needed)
for vm in $(virsh list --all --name | grep '^rocky8-'); do
    virsh destroy $vm 2>/dev/null || true
    virsh undefine $vm
    rm -f /var/lib/libvirt/images/${vm}.qcow2
done
```
