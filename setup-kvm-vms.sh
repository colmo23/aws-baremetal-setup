#!/usr/bin/env bash
# setup-kvm-vms.sh — Provision N KVM VMs on an AWS bare metal host (Rocky Linux 8)
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration — override any of these with CLI flags
# ---------------------------------------------------------------------------
VM_COUNT=3
VM_NAME_PREFIX="rocky8"
VM_CPUS=2
VM_RAM_MB=2048
VM_DISK_GB=20
VM_IMAGE_DIR="/var/lib/libvirt/images"
BASE_IMAGE_DIR="${VM_IMAGE_DIR}/base"
CLOUD_INIT_DIR="/tmp/cloud-init"
SSH_PUBLIC_KEY_FILE="${HOME}/.ssh/id_rsa.pub"
VM_USER="rocky"
OS_VARIANT="rocky8"
SKIP_INSTALL=false
SKIP_CHECKSUM=false

# Network mode: nat | bridge | ovs | ovs-middlebox
NETWORK_MODE="nat"
BRIDGE_NAME="br0"           # Linux bridge name (bridge mode)
OVS_BRIDGE="ovsbr0"         # OVS bridge name (ovs mode)
OVS_SUBNET="192.168.123"    # /24 subnet base for OVS NAT mode
# ovs-middlebox data-plane subnets
OVS_LEFT_BRIDGE="ovs-left"
OVS_RIGHT_BRIDGE="ovs-right"
OVS_LEFT_SUBNET="10.0.1"
OVS_RIGHT_SUBNET="10.0.2"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] INFO  $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN  $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR $*" >&2; exit 1; }

trap 'die "Script failed at line $LINENO"' ERR

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Provision KVM virtual machines on an AWS bare metal host running Rocky Linux 8.

Options:
  -n COUNT        Number of VMs to create (default: ${VM_COUNT})
  -p PREFIX       VM name prefix, e.g. "rocky8" -> rocky8-01 (default: ${VM_NAME_PREFIX})
  -c CPUS         vCPUs per VM (default: ${VM_CPUS})
  -r RAM_MB       RAM in MiB per VM (default: ${VM_RAM_MB})
  -d DISK_GB      Disk size in GiB per VM (default: ${VM_DISK_GB})
  -k SSH_KEY      Path to SSH public key file (default: ${SSH_PUBLIC_KEY_FILE})
  -u USER         Guest OS username to create (default: ${VM_USER})
  -i DIR          VM image directory (default: ${VM_IMAGE_DIR})
  --no-install    Skip package installation (assume packages already present)
  --skip-checksum Skip Rocky image checksum verification

Network modes (-m MODE):
  nat             NAT via libvirt default network, 192.168.122.0/24 (default)
  bridge          Linux bridge enslaving the primary interface
  ovs             OVS bridge on host; all VM traffic flows through OVS
  ovs-middlebox   3-VM topology: sender -> OVS(host) -> middlebox VM -> OVS(host) -> receiver

  -h              Show this help and exit

Examples:
  $0                              # 3 VMs, NAT networking
  $0 -n 5 -c 4 -r 4096           # 5 VMs, 4 vCPUs, 4GB RAM each
  $0 -m ovs                      # 3 VMs all connected to OVS bridge on host
  $0 -m ovs-middlebox            # sender/middlebox/receiver topology for GTP testing
  $0 -n 1 --no-install           # 1 VM, skip dnf install
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n) VM_COUNT="$2";            shift 2 ;;
            -p) VM_NAME_PREFIX="$2";      shift 2 ;;
            -c) VM_CPUS="$2";             shift 2 ;;
            -r) VM_RAM_MB="$2";           shift 2 ;;
            -d) VM_DISK_GB="$2";          shift 2 ;;
            -k) SSH_PUBLIC_KEY_FILE="$2"; shift 2 ;;
            -u) VM_USER="$2";             shift 2 ;;
            -m) NETWORK_MODE="$2";        shift 2 ;;
            -i) VM_IMAGE_DIR="$2"; BASE_IMAGE_DIR="${VM_IMAGE_DIR}/base"; shift 2 ;;
            --no-install)    SKIP_INSTALL=true;   shift ;;
            --skip-checksum) SKIP_CHECKSUM=true;  shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option: $1. Use -h for help." ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# EC2 Instance Metadata (IMDSv2-aware)
# ---------------------------------------------------------------------------
get_imds() {
    local path="$1"
    local token
    token=$(curl -sf --max-time 3 -X PUT \
        "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" 2>/dev/null || true)
    if [[ -n "$token" ]]; then
        curl -sf --max-time 3 \
            -H "X-aws-ec2-metadata-token: $token" \
            "http://169.254.169.254/latest/meta-data/${path}" 2>/dev/null || true
    else
        curl -sf --max-time 3 \
            "http://169.254.169.254/latest/meta-data/${path}" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Prerequisites check
# ---------------------------------------------------------------------------
check_prerequisites() {
    log "Checking prerequisites..."

    [[ $EUID -eq 0 ]] || die "This script must be run as root (use sudo)."

    # KVM device node — the definitive check
    [[ -c /dev/kvm ]] || die "/dev/kvm not found. KVM is not available on this host. Ensure you are using a .metal instance type."

    # AWS instance type advisory check
    local instance_type
    instance_type=$(get_imds "instance-type" || true)
    if [[ -n "$instance_type" && "$instance_type" != *.metal ]]; then
        warn "Instance type '${instance_type}' is not a bare metal type."
        warn "KVM requires a .metal instance (e.g. c5.metal, m6i.metal)."
    elif [[ -n "$instance_type" ]]; then
        log "Instance type: ${instance_type} (bare metal confirmed)"
    fi

    # Required commands (when skipping install)
    if [[ "$SKIP_INSTALL" == true ]]; then
        local required_cmds=(virsh virt-install qemu-img wget curl)
        for cmd in "${required_cmds[@]}"; do
            command -v "$cmd" &>/dev/null || die "Required command not found: ${cmd}. Run without --no-install to install packages."
        done
        if [[ "$NETWORK_MODE" == ovs* ]]; then
            command -v ovs-vsctl &>/dev/null || die "ovs-vsctl not found. Install openvswitch or run without --no-install."
        fi
    fi

    # SSH public key
    [[ -f "$SSH_PUBLIC_KEY_FILE" ]] || die "SSH public key not found: ${SSH_PUBLIC_KEY_FILE}. Use -k to specify a key file."

    # Disk space check
    mkdir -p "$VM_IMAGE_DIR"
    local count_for_check=$VM_COUNT
    [[ "$NETWORK_MODE" == "ovs-middlebox" ]] && count_for_check=3
    local required_gb=$(( count_for_check * VM_DISK_GB + 15 ))
    local available_kb
    available_kb=$(df "$VM_IMAGE_DIR" | awk 'NR==2 {print $4}')
    local available_gb=$(( available_kb / 1024 / 1024 ))
    if [[ $available_gb -lt $required_gb ]]; then
        die "Insufficient disk space on ${VM_IMAGE_DIR}. Need ${required_gb}G, have ${available_gb}G."
    fi
    log "Disk space OK: ${available_gb}G available, ${required_gb}G required."
}

# ---------------------------------------------------------------------------
# Package installation
# ---------------------------------------------------------------------------
install_packages() {
    if [[ "$SKIP_INSTALL" == true ]]; then
        log "Skipping package installation (--no-install)."
        return
    fi

    log "Installing required packages..."

    dnf install -y epel-release
    dnf install -y \
        qemu-kvm \
        libvirt \
        libvirt-client \
        libvirt-daemon-config-network \
        libvirt-daemon-driver-qemu \
        virt-install \
        cloud-utils \
        genisoimage \
        bridge-utils \
        wget \
        curl \
        xz

    if [[ "$NETWORK_MODE" == ovs* ]]; then
        log "Installing Open vSwitch..."
        dnf install -y openvswitch libibverbs
        systemctl enable --now openvswitch
    fi

    log "Enabling and starting libvirtd..."
    systemctl enable --now libvirtd

    if command -v virt-host-validate &>/dev/null; then
        virt-host-validate qemu || warn "virt-host-validate reported issues (may be non-fatal)."
    fi
}

# ---------------------------------------------------------------------------
# Network setup — dispatcher
# ---------------------------------------------------------------------------
setup_network() {
    log "Configuring network (mode: ${NETWORK_MODE})..."
    case "$NETWORK_MODE" in
        nat)             setup_nat_network ;;
        bridge)          setup_bridge_network ;;
        ovs)             setup_ovs_host_network ;;
        ovs-middlebox)   setup_nat_network; setup_ovs_middlebox_bridges ;;
        *) die "Unknown NETWORK_MODE: ${NETWORK_MODE}. Use nat, bridge, ovs, or ovs-middlebox." ;;
    esac
}

# ---------------------------------------------------------------------------
# NAT network (libvirt default)
# ---------------------------------------------------------------------------
setup_nat_network() {
    if ! virsh net-info default &>/dev/null; then
        log "Creating default libvirt NAT network..."
        virsh net-define /usr/share/libvirt/networks/default.xml 2>/dev/null || true
    fi

    local net_state
    net_state=$(virsh net-info default 2>/dev/null | awk '/^Active:/ {print $2}')
    if [[ "$net_state" != "yes" ]]; then
        log "Starting default libvirt network..."
        virsh net-start default
    else
        log "Default libvirt network already active."
    fi

    virsh net-autostart default
    log "NAT network (192.168.122.0/24) ready."
}

# ---------------------------------------------------------------------------
# Linux bridge network
# ---------------------------------------------------------------------------
setup_bridge_network() {
    warn "Bridge networking requires disabling source/dest check on the AWS ENI."
    warn "Ensure the instance has an IAM role with ec2:ModifyNetworkInterfaceAttribute."

    local primary_if
    primary_if=$(ip route | awk '/^default/ {print $5; exit}')
    log "Primary interface: ${primary_if}"

    if ip link show "$BRIDGE_NAME" &>/dev/null; then
        log "Bridge ${BRIDGE_NAME} already exists, skipping creation."
    else
        log "Creating bridge ${BRIDGE_NAME}..."
        nmcli connection add type bridge ifname "$BRIDGE_NAME" con-name "$BRIDGE_NAME"
        nmcli connection add type ethernet ifname "$primary_if" master "$BRIDGE_NAME" con-name "${BRIDGE_NAME}-slave"
        nmcli connection modify "$BRIDGE_NAME" bridge.stp no
        nmcli connection up "$BRIDGE_NAME"
    fi

    local instance_id eni_id
    instance_id=$(get_imds "instance-id")
    if [[ -n "$instance_id" ]] && command -v aws &>/dev/null; then
        eni_id=$(aws ec2 describe-instances \
            --instance-ids "$instance_id" \
            --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' \
            --output text 2>/dev/null || true)
        if [[ -n "$eni_id" && "$eni_id" != "None" ]]; then
            log "Disabling source/dest check on ENI ${eni_id}..."
            aws ec2 modify-network-interface-attribute \
                --network-interface-id "$eni_id" \
                --no-source-dest-check
        else
            warn "Could not determine ENI ID. Disable source/dest check manually."
        fi
    else
        warn "aws CLI not available or not on EC2. Disable source/dest check manually."
    fi
}

# ---------------------------------------------------------------------------
# OVS host bridge network
#
# Topology:  VM-tap → ovsbr0 (OVS) → ovsbr0-mgmt (internal port) → NAT → internet
#
# All inter-VM traffic flows through ovsbr0 and can be controlled with
# ovs-ofctl flow rules (including GTP/UDP matching).
# ---------------------------------------------------------------------------
setup_ovs_host_network() {
    systemctl enable --now openvswitch

    # Create OVS bridge
    ovs-vsctl --may-exist add-br "$OVS_BRIDGE"

    # Internal management port: gives the host an IP on the OVS bridge so
    # dnsmasq can serve DHCP and iptables can NAT VM traffic.
    local mgmt_port="${OVS_BRIDGE}-mgmt"
    ovs-vsctl --may-exist add-port "$OVS_BRIDGE" "$mgmt_port" \
        -- set Interface "$mgmt_port" type=internal
    ip addr add "${OVS_SUBNET}.1/24" dev "$mgmt_port" 2>/dev/null || true
    ip link set "$mgmt_port" up
    ip link set "$OVS_BRIDGE" up

    # IP forwarding + NAT masquerade
    echo 1 > /proc/sys/net/ipv4/ip_forward
    iptables -t nat -C POSTROUTING \
        -s "${OVS_SUBNET}.0/24" ! -d "${OVS_SUBNET}.0/24" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING \
        -s "${OVS_SUBNET}.0/24" ! -d "${OVS_SUBNET}.0/24" -j MASQUERADE

    # dnsmasq for DHCP on the OVS subnet
    local lease_file="/var/lib/libvirt/dnsmasq/${OVS_BRIDGE}.leases"
    local pid_file="/var/run/dnsmasq-${OVS_BRIDGE}.pid"
    mkdir -p /var/lib/libvirt/dnsmasq

    if [[ -f "$pid_file" ]] && kill -0 "$(cat "$pid_file")" 2>/dev/null; then
        log "dnsmasq for ${OVS_BRIDGE} already running."
    else
        log "Starting dnsmasq for OVS subnet ${OVS_SUBNET}.0/24..."
        dnsmasq \
            --strict-order \
            --except-interface=lo \
            --interface="$mgmt_port" \
            --bind-interfaces \
            --listen-address="${OVS_SUBNET}.1" \
            --dhcp-range="${OVS_SUBNET}.100,${OVS_SUBNET}.254,255.255.255.0,12h" \
            --dhcp-no-override \
            --pid-file="$pid_file" \
            --dhcp-leasefile="$lease_file"
    fi

    # Define a libvirt network so virt-install can attach VMs to ovsbr0
    define_libvirt_ovs_network "ovs-network" "$OVS_BRIDGE"

    log "OVS host bridge (${OVS_BRIDGE}) ready. Subnet: ${OVS_SUBNET}.0/24"
    log "Apply flow rules with: ovs-ofctl add-flow ${OVS_BRIDGE} '<match>,actions=<action>'"
}

# ---------------------------------------------------------------------------
# OVS middlebox bridges
#
# Creates two isolated OVS bridges for the data plane:
#   ovs-left:  sender ←→ middlebox eth1
#   ovs-right: middlebox eth2 ←→ receiver
#
# Management (eth0) for all VMs is on the NAT network (setup_nat_network).
# ---------------------------------------------------------------------------
setup_ovs_middlebox_bridges() {
    systemctl enable --now openvswitch

    for br in "$OVS_LEFT_BRIDGE" "$OVS_RIGHT_BRIDGE"; do
        ovs-vsctl --may-exist add-br "$br"
        ip link set "$br" up
        log "OVS bridge ready: ${br}"
        define_libvirt_ovs_network "$br" "$br"
    done

    log "Middlebox data-plane bridges ready."
    log "  Left  (${OVS_LEFT_BRIDGE}):  ${OVS_LEFT_SUBNET}.0/24"
    log "  Right (${OVS_RIGHT_BRIDGE}): ${OVS_RIGHT_SUBNET}.0/24"
}

# ---------------------------------------------------------------------------
# Define a libvirt network backed by an OVS bridge
# ---------------------------------------------------------------------------
define_libvirt_ovs_network() {
    local net_name="$1"
    local bridge_name="$2"

    if virsh net-info "$net_name" &>/dev/null; then
        log "libvirt network '${net_name}' already defined."
        local state
        state=$(virsh net-info "$net_name" | awk '/^Active:/ {print $2}')
        [[ "$state" != "yes" ]] && virsh net-start "$net_name"
        virsh net-autostart "$net_name"
        return
    fi

    local xml
    xml=$(mktemp /tmp/ovs-net-XXXXXX.xml)
    cat > "$xml" <<EOF
<network>
  <name>${net_name}</name>
  <forward mode='bridge'/>
  <bridge name='${bridge_name}'/>
  <virtualport type='openvswitch'/>
</network>
EOF
    virsh net-define "$xml"
    virsh net-start "$net_name"
    virsh net-autostart "$net_name"
    rm -f "$xml"
    log "libvirt OVS network defined: ${net_name} -> ${bridge_name}"
}

# ---------------------------------------------------------------------------
# Base image download
# ---------------------------------------------------------------------------
download_base_image() {
    local arch
    arch=$(uname -m)

    local image_name="Rocky-8-GenericCloud-Base.latest.${arch}.qcow2"
    local image_url="https://dl.rockylinux.org/pub/rocky/8/images/${arch}/${image_name}"
    local checksum_url="https://dl.rockylinux.org/pub/rocky/8/images/${arch}/Rocky-8-GenericCloud-Base.latest.${arch}.qcow2.CHECKSUM"
    local base_image="${BASE_IMAGE_DIR}/${image_name}"

    mkdir -p "$BASE_IMAGE_DIR"

    if [[ -f "$base_image" ]]; then
        log "Base image already exists: ${base_image}"
    else
        log "Downloading Rocky 8 base image (${arch})..."
        log "URL: ${image_url}"
        wget -O "$base_image" "$image_url"
        log "Download complete."
    fi

    if [[ "$SKIP_CHECKSUM" == false ]]; then
        log "Verifying checksum..."
        local checksum_file="${BASE_IMAGE_DIR}/Rocky-8.CHECKSUM"
        wget -q -O "$checksum_file" "$checksum_url"
        local expected_hash
        expected_hash=$(grep "$(basename "$base_image")" "$checksum_file" | awk '{print $NF}' | tr -d '[:space:]')
        if [[ -z "$expected_hash" ]]; then
            warn "Could not extract checksum from file — skipping verification."
        else
            local actual_hash
            actual_hash=$(sha256sum "$base_image" | awk '{print $1}')
            if [[ "$actual_hash" == "$expected_hash" ]]; then
                log "Checksum verified OK."
            else
                rm -f "$base_image"
                die "Checksum mismatch for ${base_image}. Expected: ${expected_hash}, Got: ${actual_hash}. File removed."
            fi
        fi
    else
        log "Skipping checksum verification (--skip-checksum)."
    fi

    BASE_IMAGE="$base_image"
}

# ---------------------------------------------------------------------------
# Cloud-init seed ISO generation
# ---------------------------------------------------------------------------
# Extra network config injected for specific VM roles in middlebox mode.
# Pass as third argument: a YAML string appended to user-data.
create_cloud_init_iso() {
    local vm_name="$1"
    local extra_network_config="${2:-}"
    local vm_dir="${CLOUD_INIT_DIR}/${vm_name}"
    local iso_path="${vm_dir}/cidata.iso"

    mkdir -p "$vm_dir"

    local ssh_pubkey
    ssh_pubkey=$(cat "$SSH_PUBLIC_KEY_FILE")

    cat > "${vm_dir}/meta-data" <<EOF
instance-id: ${vm_name}
local-hostname: ${vm_name}
EOF

    cat > "${vm_dir}/user-data" <<EOF
#cloud-config
users:
  - name: ${VM_USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${ssh_pubkey}

chpasswd:
  list: |
    root:changeme
    ${VM_USER}:changeme
  expire: False

growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true

packages:
  - bash-completion
  - vim
  - curl
EOF

    if [[ -n "$extra_network_config" ]]; then
        echo "" >> "${vm_dir}/user-data"
        echo "$extra_network_config" >> "${vm_dir}/user-data"
    fi

    if command -v cloud-localds &>/dev/null; then
        cloud-localds "$iso_path" "${vm_dir}/user-data" "${vm_dir}/meta-data"
    else
        genisoimage \
            -output "$iso_path" \
            -volid cidata \
            -joliet -rock \
            "${vm_dir}/user-data" \
            "${vm_dir}/meta-data"
    fi

    echo "$iso_path"
}

# ---------------------------------------------------------------------------
# VM creation (standard — nat, bridge, ovs modes)
# ---------------------------------------------------------------------------
create_vm() {
    local index="$1"
    local vm_name
    vm_name=$(printf "%s-%02d" "$VM_NAME_PREFIX" "$index")
    local vm_disk="${VM_IMAGE_DIR}/${vm_name}.qcow2"

    log "--- Creating VM: ${vm_name} ---"

    if virsh dominfo "$vm_name" &>/dev/null; then
        log "VM ${vm_name} already exists, skipping."
        return
    fi

    if [[ ! -f "$vm_disk" ]]; then
        log "Creating disk overlay: ${vm_disk} (${VM_DISK_GB}G)"
        qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMAGE" "$vm_disk" "${VM_DISK_GB}G"
    else
        log "Disk already exists: ${vm_disk}"
    fi

    local cidata_iso
    cidata_iso=$(create_cloud_init_iso "$vm_name")

    local net_arg
    case "$NETWORK_MODE" in
        nat)    net_arg="network=default,model=virtio" ;;
        bridge) net_arg="bridge=${BRIDGE_NAME},model=virtio" ;;
        ovs)    net_arg="network=ovs-network,model=virtio,virtualport_type=openvswitch" ;;
    esac

    log "Running virt-install for ${vm_name}..."
    virt-install \
        --name "$vm_name" \
        --vcpus "$VM_CPUS" \
        --memory "$VM_RAM_MB" \
        --disk "path=${vm_disk},format=qcow2,bus=virtio" \
        --disk "path=${cidata_iso},device=cdrom" \
        --os-variant "$OS_VARIANT" \
        --network "$net_arg" \
        --cpu host-passthrough \
        --graphics none \
        --console pty,target_type=serial \
        --import \
        --noautoconsole \
        --wait 0

    log "VM ${vm_name} created and booting."
}

# ---------------------------------------------------------------------------
# OVS middlebox topology VM creation
#
# Creates three VMs wired as:
#
#   [sender]─eth1──[ovs-left]──eth1─[middlebox]─eth2──[ovs-right]──eth1─[receiver]
#      eth0─[NAT]                      eth0─[NAT]                      eth0─[NAT]
#
# Management (eth0) is on the NAT network for SSH access.
# Data plane interfaces use static IPs configured via cloud-init.
# ---------------------------------------------------------------------------
create_ovs_middlebox_vms() {
    local sender="${VM_NAME_PREFIX}-sender"
    local middlebox="${VM_NAME_PREFIX}-middlebox"
    local receiver="${VM_NAME_PREFIX}-receiver"

    # Static IP network config snippets (appended to cloud-init user-data)
    local sender_net
    sender_net=$(cat <<'EOF'
write_files:
  - path: /etc/sysconfig/network-scripts/ifcfg-eth1
    content: |
      DEVICE=eth1
      BOOTPROTO=none
      ONBOOT=yes
      IPADDR=10.0.1.1
      PREFIX=24
runcmd:
  - ifup eth1
EOF
)

    local middlebox_net
    middlebox_net=$(cat <<'EOF'
write_files:
  - path: /etc/sysconfig/network-scripts/ifcfg-eth1
    content: |
      DEVICE=eth1
      BOOTPROTO=none
      ONBOOT=yes
      IPADDR=10.0.1.2
      PREFIX=24
  - path: /etc/sysconfig/network-scripts/ifcfg-eth2
    content: |
      DEVICE=eth2
      BOOTPROTO=none
      ONBOOT=yes
      IPADDR=10.0.2.1
      PREFIX=24
runcmd:
  - ifup eth1
  - ifup eth2
  - sysctl -w net.ipv4.ip_forward=1
EOF
)

    local receiver_net
    receiver_net=$(cat <<'EOF'
write_files:
  - path: /etc/sysconfig/network-scripts/ifcfg-eth1
    content: |
      DEVICE=eth1
      BOOTPROTO=none
      ONBOOT=yes
      IPADDR=10.0.2.2
      PREFIX=24
runcmd:
  - ifup eth1
EOF
)

    local mgmt_net="network=default,model=virtio"
    local left_net="network=${OVS_LEFT_BRIDGE},model=virtio,virtualport_type=openvswitch"
    local right_net="network=${OVS_RIGHT_BRIDGE},model=virtio,virtualport_type=openvswitch"

    _create_middlebox_vm "$sender"    "$sender_net"    "$mgmt_net" "$left_net"
    _create_middlebox_vm "$middlebox" "$middlebox_net" "$mgmt_net" "$left_net" "$right_net"
    _create_middlebox_vm "$receiver"  "$receiver_net"  "$mgmt_net" "$right_net"
}

_create_middlebox_vm() {
    local vm_name="$1"
    local extra_net_config="$2"
    shift 2
    local net_args=("$@")   # remaining args are --network values

    local vm_disk="${VM_IMAGE_DIR}/${vm_name}.qcow2"

    log "--- Creating VM: ${vm_name} ---"

    if virsh dominfo "$vm_name" &>/dev/null; then
        log "VM ${vm_name} already exists, skipping."
        return
    fi

    if [[ ! -f "$vm_disk" ]]; then
        log "Creating disk overlay: ${vm_disk} (${VM_DISK_GB}G)"
        qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMAGE" "$vm_disk" "${VM_DISK_GB}G"
    fi

    local cidata_iso
    cidata_iso=$(create_cloud_init_iso "$vm_name" "$extra_net_config")

    local network_flags=()
    for n in "${net_args[@]}"; do
        network_flags+=(--network "$n")
    done

    virt-install \
        --name "$vm_name" \
        --vcpus "$VM_CPUS" \
        --memory "$VM_RAM_MB" \
        --disk "path=${vm_disk},format=qcow2,bus=virtio" \
        --disk "path=${cidata_iso},device=cdrom" \
        --os-variant "$OS_VARIANT" \
        "${network_flags[@]}" \
        --cpu host-passthrough \
        --graphics none \
        --console pty,target_type=serial \
        --import \
        --noautoconsole \
        --wait 0

    log "VM ${vm_name} created and booting."
}

# ---------------------------------------------------------------------------
# Post-boot IP discovery
# ---------------------------------------------------------------------------
get_vm_ip() {
    local vm_name="$1"
    local leases_file

    case "$NETWORK_MODE" in
        ovs)   leases_file="/var/lib/libvirt/dnsmasq/${OVS_BRIDGE}.leases" ;;
        *)     leases_file="/var/lib/libvirt/dnsmasq/default.leases" ;;
    esac

    local mac
    mac=$(virsh domiflist "$vm_name" 2>/dev/null | awk '/network|bridge/ {print $5; exit}')
    [[ -z "$mac" ]] && return
    [[ -f "$leases_file" ]] && grep -i "$mac" "$leases_file" | awk '{print $3}' || true
}

wait_for_vms() {
    if [[ "$NETWORK_MODE" == "bridge" ]]; then
        log "Bridge mode: skipping DHCP lease polling. Check your DHCP server for VM IPs."
        return
    fi

    if [[ "$NETWORK_MODE" == "ovs-middlebox" ]]; then
        # Management IPs are on NAT; data-plane IPs are static
        log "Middlebox mode: polling NAT leases for management IPs..."
        local names=(
            "${VM_NAME_PREFIX}-sender"
            "${VM_NAME_PREFIX}-middlebox"
            "${VM_NAME_PREFIX}-receiver"
        )
        declare -A vm_ips
        for vm_name in "${names[@]}"; do
            local ip elapsed=0
            while [[ $elapsed -lt 120 ]]; do
                ip=$(get_vm_ip "$vm_name")
                if [[ -n "$ip" ]]; then vm_ips["$vm_name"]="$ip"; break; fi
                sleep 5; elapsed=$(( elapsed + 5 ))
            done
            [[ -z "${vm_ips[$vm_name]:-}" ]] && vm_ips["$vm_name"]="(timeout)"
        done
        print_summary vm_ips
        print_middlebox_info
        return
    fi

    log "Waiting for VMs to obtain DHCP leases (up to 120s each)..."

    local timeout=120
    declare -A vm_ips

    for (( i=1; i<=VM_COUNT; i++ )); do
        local vm_name
        vm_name=$(printf "%s-%02d" "$VM_NAME_PREFIX" "$i")
        local elapsed=0
        local ip=""

        while [[ $elapsed -lt $timeout ]]; do
            ip=$(get_vm_ip "$vm_name")
            if [[ -n "$ip" ]]; then vm_ips["$vm_name"]="$ip"; break; fi
            sleep 5; elapsed=$(( elapsed + 5 ))
        done

        [[ -z "$ip" ]] && vm_ips["$vm_name"]="(timeout — check: virsh console ${vm_name})"
    done

    print_summary vm_ips
    [[ "$NETWORK_MODE" == ovs* ]] && print_ovs_info
}

print_summary() {
    local -n _ips=$1

    echo ""
    echo "======================================================================"
    echo "  VM Provisioning Summary"
    echo "======================================================================"
    printf "  %-25s %-20s %-10s\n" "VM Name" "Mgmt IP" "Status"
    printf "  %-25s %-20s %-10s\n" "-------" "-------" "------"
    for vm_name in $(echo "${!_ips[@]}" | tr ' ' '\n' | sort); do
        local status
        status=$(virsh domstate "$vm_name" 2>/dev/null || echo "unknown")
        printf "  %-25s %-20s %-10s\n" "$vm_name" "${_ips[$vm_name]}" "$status"
    done
    echo "======================================================================"
    echo ""
    echo "  SSH access (once cloud-init completes, ~60s after boot):"
    for vm_name in $(echo "${!_ips[@]}" | tr ' ' '\n' | sort); do
        local ip="${_ips[$vm_name]}"
        [[ "$ip" != "(timeout"* ]] && echo "    ssh ${VM_USER}@${ip}"
    done
    echo ""
    echo "  Serial console: virsh console <name>   (Ctrl+] to exit)"
    echo "======================================================================"
}

print_ovs_info() {
    echo ""
    echo "  OVS bridge: ${OVS_BRIDGE}"
    echo "  View ports:     ovs-vsctl show"
    echo "  View flows:     ovs-ofctl dump-flows ${OVS_BRIDGE}"
    echo ""
    echo "  Example GTP-U (UDP/2152) flow rules:"
    echo "    # Drop all GTP-U traffic between VMs:"
    echo "    ovs-ofctl add-flow ${OVS_BRIDGE} 'udp,tp_dst=2152,actions=drop'"
    echo ""
    echo "    # Mirror GTP-U to a monitoring port (port 3):"
    echo "    ovs-ofctl add-flow ${OVS_BRIDGE} 'udp,tp_dst=2152,actions=output:3,normal'"
    echo ""
    echo "    # Match on specific TEID (requires OVS 2.13+ with GTP extension):"
    echo "    ovs-ofctl add-flow ${OVS_BRIDGE} 'tun_id=<teid>,actions=drop'"
    echo "======================================================================"
}

print_middlebox_info() {
    echo ""
    echo "  Middlebox topology:"
    echo "    ${VM_NAME_PREFIX}-sender    eth1: ${OVS_LEFT_SUBNET}.1/24   -> ovs-left"
    echo "    ${VM_NAME_PREFIX}-middlebox eth1: ${OVS_LEFT_SUBNET}.2/24   -> ovs-left"
    echo "                        eth2: ${OVS_RIGHT_SUBNET}.1/24  -> ovs-right"
    echo "    ${VM_NAME_PREFIX}-receiver  eth1: ${OVS_RIGHT_SUBNET}.2/24  -> ovs-right"
    echo ""
    echo "  OVS bridges (host):"
    echo "    ovs-vsctl show"
    echo "    ovs-ofctl dump-flows ${OVS_LEFT_BRIDGE}"
    echo "    ovs-ofctl dump-flows ${OVS_RIGHT_BRIDGE}"
    echo ""
    echo "  Example: filter GTP-U on the left segment:"
    echo "    ovs-ofctl add-flow ${OVS_LEFT_BRIDGE} 'udp,tp_dst=2152,actions=drop'"
    echo "======================================================================"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    log "======================================================================"
    log "  KVM VM Setup — AWS Bare Metal / Rocky Linux 8"
    log "======================================================================"
    log "  Network mode: ${NETWORK_MODE}"
    if [[ "$NETWORK_MODE" == "ovs-middlebox" ]]; then
        log "  VMs:   ${VM_NAME_PREFIX}-sender / -middlebox / -receiver"
    else
        log "  VM count:    ${VM_COUNT}  (${VM_NAME_PREFIX}-01 .. $(printf '%02d' $VM_COUNT))"
    fi
    log "  vCPUs/VM:    ${VM_CPUS}"
    log "  RAM/VM:      ${VM_RAM_MB} MiB"
    log "  Disk/VM:     ${VM_DISK_GB} GiB"
    log "  SSH key:     ${SSH_PUBLIC_KEY_FILE}"
    log "======================================================================"

    check_prerequisites
    install_packages
    setup_network
    download_base_image

    if [[ "$NETWORK_MODE" == "ovs-middlebox" ]]; then
        create_ovs_middlebox_vms
    else
        for (( i=1; i<=VM_COUNT; i++ )); do
            create_vm "$i"
        done
    fi

    wait_for_vms

    log "Done."
}

main "$@"
