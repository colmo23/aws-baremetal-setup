# Implementation Plan: KVM VMs on AWS Bare Metal (Rocky Linux 8)

## Overview

Single self-contained Bash script (`setup-kvm-vms.sh`) to provision N KVM VMs on an AWS bare metal instance running Rocky Linux 8.

**Bash is recommended** over Python — the task is pure sysadmin shell operations with no complex logic that would benefit from Python.

---

## Phase 1: Prerequisites & Package Installation

- Verify `/dev/kvm` exists (definitive KVM availability check)
- Check running on a `.metal` instance type via EC2 metadata (IMDSv2-aware)
- Check available disk space: `(VM_COUNT × DISK_GB) + 10G` for the base image
- Install packages:
  ```
  qemu-kvm libvirt libvirt-client virt-install
  cloud-utils genisoimage bridge-utils wget curl xz epel-release
  ```
- `systemctl enable --now libvirtd`

---

## Phase 2: KVM/Libvirt Networking

**Default: NAT mode** (libvirt `default` network, `192.168.122.0/24`)
- No AWS-level changes needed; all VM traffic exits via the host ENI
- `virsh net-start default && virsh net-autostart default`

**Optional: Bridge mode** (controlled by `NETWORK_MODE=bridge`)
- Uses `nmcli` to create `br0` enslaving the primary interface
- Requires disabling source/dest check on the AWS ENI via `aws ec2 modify-network-interface-attribute`

---

## Phase 3: Rocky 8 Base Image

- Download Rocky 8 GenericCloud qcow2 from `dl.rockylinux.org` into `/var/lib/libvirt/images/base/`
- Auto-detect arch (`x86_64` vs `aarch64` for Graviton bare metal)
- Verify checksum (skippable with `--skip-checksum`)
- Base image is used as a **read-only backing file** — each VM gets a thin qcow2 overlay:
  ```bash
  qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMAGE" "$VM_DISK" "${DISK_SIZE}G"
  ```

---

## Phase 4: Cloud-Init & VM Creation

Each VM gets a cloud-init seed ISO with:
- **`meta-data`**: instance-id + hostname
- **`user-data`**: SSH key injection, sudo user, `growpart`/`resize_rootfs` (to expand root partition), optional packages

Built with `cloud-localds` (from `cloud-utils`).

`virt-install` flags per VM:
```bash
virt-install \
  --name "${VM_NAME}" --vcpus $VM_CPUS --memory $VM_RAM_MB \
  --disk path=...,format=qcow2,bus=virtio \
  --disk path=...-cidata.iso,device=cdrom \
  --os-variant rocky8 --network network=default,model=virtio \
  --cpu host-passthrough \
  --graphics none --console pty,target_type=serial \
  --import --noautoconsole --wait 0
```

Key flags:
- `--import`: skip installer, boot directly from the qcow2
- `--cpu host-passthrough`: expose full host CPU on bare metal
- `--noautoconsole --wait 0`: return immediately; cloud-init runs asynchronously in the VM

Idempotency: skip VM/disk creation if they already exist.

---

## Phase 5: Post-Boot IP Discovery

Poll `/var/lib/libvirt/dnsmasq/default.leases` (matching by MAC address) with a 120s timeout, then print a summary table:

```
VM Name       IP Address        Status
rocky8-01     192.168.122.10    running
rocky8-02     192.168.122.11    running
rocky8-03     192.168.122.12    running
```

---

## Configuration Block (top of script)

```bash
VM_COUNT=3
VM_NAME_PREFIX="rocky8"
VM_CPUS=2
VM_RAM_MB=2048
VM_DISK_GB=20
SSH_PUBLIC_KEY_FILE="${HOME}/.ssh/id_rsa.pub"
NETWORK_MODE="nat"
VM_IMAGE_DIR="/var/lib/libvirt/images"
```

All overridable via CLI flags: `-n COUNT -c CPUS -r RAM -d DISK -k SSH_KEY --no-install --skip-checksum`

---

## Script Structure

```
setup-kvm-vms.sh
  |-- CONFIG BLOCK (all variables)
  |-- parse_args()
  |-- check_prerequisites()     — /dev/kvm, root, disk space, AWS instance type
  |-- install_packages()        — dnf + systemctl, idempotent
  |-- setup_network()           — nat or bridge
  |-- download_base_image()     — wget + optional checksum verify
  |-- create_cloud_init_iso()   — generates meta-data, user-data, runs cloud-localds
  |-- create_vm()               — qemu-img overlay + create_cloud_init_iso + virt-install
  |-- wait_for_vms()            — polls DHCP leases, prints summary table
  |-- main()
        ├── parse_args
        ├── check_prerequisites
        ├── install_packages
        ├── setup_network
        ├── download_base_image
        ├── for i in 1..VM_COUNT: create_vm
        └── wait_for_vms
```

---

## AWS-Specific Considerations

| Item | Detail |
|---|---|
| Instance type | Must be `.metal` — KVM requires bare metal for `/dev/kvm` |
| EBS volume | Launch with ≥100GB root volume (or mount a separate data EBS and set `VM_IMAGE_DIR`) |
| Security groups | No changes needed for NAT mode; ports must be opened for bridged mode |
| Source/dest check | Only needs disabling for bridge mode |
| IMDSv2 | Metadata calls use PUT token-based auth |
| CPU model | `host-passthrough` is safe and optimal on bare metal |

### Supported Bare Metal Instance Families

- `c5.metal`, `c5n.metal`, `c6i.metal`, `c6a.metal` — compute-optimised
- `m5.metal`, `m5n.metal`, `m6i.metal` — general purpose
- `r5.metal`, `r6i.metal` — memory-optimised
- `c6g.metal`, `m6g.metal` — Graviton (aarch64)

---

## Key Design Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Disk provisioning | qcow2 overlay per VM | Download base once; fast creation; thin-provisioned |
| Guest configuration | cloud-init seed ISO | Runs inside VM; no libguestfs dependency |
| ISO creation tool | `cloud-localds` | Cleaner than raw `genisoimage`; purpose-built for cloud-init |
| Networking default | NAT (virbr0) | No AWS-level changes required; works on any bare metal instance |
| Language | Bash | No external dependencies; maps naturally to shell operations |

---

## Files to Create

1. **`setup-kvm-vms.sh`** — the main deliverable
2. **`README.md`** — documents instance type requirements, IAM permissions (bridge mode), variable reference, SSH access instructions
