#!/usr/bin/env bash
# Build (or rebuild) a Proxmox VM sized like an AWS instance, for load testing.
# Run on the Proxmox host as root:  ./make-instance.sh c5.large
#
# Matches vCPU count/topology, RAM (no swap, no balloon) and EBS-style disk
# limits. It does NOT match per-core CPU speed (Haswell 2.5 GHz here vs
# ~3.5 GHz Skylake/Cascade Lake on c5), so compare runs against each other,
# not against real AWS numbers.
#
# Overridable with env vars: VMID IP GW STORAGE CORE SSHKEY
set -euo pipefail

PROFILE="${1:-}"
VMID="${VMID:-200}"
IP="${IP:-10.10.10.50}"
GW="${GW:-10.10.10.1}"
STORAGE="${STORAGE:-local-lvm}"
CORE="${CORE:-2}"                 # physical core whose hyperthreads the VM gets
SSHKEY="${SSHKEY:-/root/loadtest.pub}"
IMG_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
IMG="/var/lib/vz/template/noble-server-cloudimg-amd64.img"

# profile -> vcpus memory_mib iops mbps
case "$PROFILE" in
  c5.large)  SPEC="2 4096 3000 125" ;;
  m5.large)  SPEC="2 8192 3000 125" ;;
  t2.small)  SPEC="1 2048 3000 125" ;;   # no CPU credit model yet
  t2.micro)  SPEC="1 1024 3000 125" ;;   # no CPU credit model yet
  *) echo "usage: $0 {c5.large|m5.large|t2.small|t2.micro}" >&2; exit 1 ;;
esac
read -r VCPUS MEM IOPS MBPS <<<"$SPEC"
NAME="loadtest-${PROFILE/./-}"

[[ -f "$SSHKEY" ]] || { echo "missing $SSHKEY (copy your public key there)" >&2; exit 1; }

# vCPU pinning: an AWS vCPU is one hyperthread, so 2 vCPU = both threads of one core.
SIBLINGS=$(cat "/sys/devices/system/cpu/cpu${CORE}/topology/thread_siblings_list")
if [[ "$VCPUS" == 1 ]]; then AFFINITY="${SIBLINGS%%[,-]*}"; else AFFINITY="$SIBLINGS"; fi

# Only ever replace a VM this script made.
if qm status "$VMID" &>/dev/null; then
  OLD=$(qm config "$VMID" | awk '/^name:/{print $2}')
  [[ "$OLD" == loadtest-* ]] || { echo "VM $VMID is '$OLD', not a loadtest VM; refusing" >&2; exit 1; }
  echo "destroying old $OLD ($VMID)"
  qm stop "$VMID" --skiplock 1 || true
  qm destroy "$VMID" --purge 1
elif ping -c1 -W1 "$IP" &>/dev/null; then
  echo "$IP already answers ping; pick another IP=" >&2; exit 1
fi

[[ -f "$IMG" ]] || wget -O "$IMG" "$IMG_URL"

qm create "$VMID" --name "$NAME" --cores "$VCPUS" --sockets 1 --cpu host \
  --memory "$MEM" --balloon 0 --net0 virtio,bridge=vmbr0 \
  --scsihw virtio-scsi-single --ostype l26 --agent 0 --affinity "$AFFINITY"
qm set "$VMID" --scsi0 "${STORAGE}:0,import-from=${IMG},iothread=1,iops_rd=${IOPS},iops_wr=${IOPS},mbps_rd=${MBPS},mbps_wr=${MBPS}"
qm disk resize "$VMID" scsi0 20G
qm set "$VMID" --ide2 "${STORAGE}:cloudinit" --boot order=scsi0 --serial0 socket --vga serial0
qm set "$VMID" --ciuser james --sshkeys "$SSHKEY" \
  --ipconfig0 "ip=${IP}/24,gw=${GW}" --nameserver 1.1.1.1
qm start "$VMID"

echo "waiting for ssh on $IP ..."
for _ in $(seq 60); do
  if timeout 2 bash -c "</dev/tcp/${IP}/22" 2>/dev/null; then
    echo "up: $NAME (vmid $VMID, $VCPUS vCPU on cpus $AFFINITY, ${MEM} MiB, ${IOPS} IOPS / ${MBPS} MB/s)"
    exit 0
  fi
  sleep 3
done
echo "VM started but ssh not reachable after 3 min; check: qm terminal $VMID" >&2
exit 1
