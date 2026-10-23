#!/bin/sh
# Basis-Vorlage für E2E-Läufe auf dem Proxmox der Sandbox, als root auf dem
# Proxmox-Host. Debian 13 (Cloud-Image) aktualisiert, ZFS aus Debian
# (contrib, DKMS) – nur für Tests; im Produkt kommt bashclub-zfs-kernel.
# Sonst nichts Freehold-Spezifisches: Was ausgeliefert wird, installiert
# der Lauf selbst. Aufruf: [APT_PROXY=http://10.91.0.20:3142] base.sh [vmid]
# APT_PROXY: Paket-Cache (apt-cacher-ng), bleibt in der Vorlage eingetragen,
# damit alle Klone ihn nutzen.
set -eu
vmid=${1:-9201}
proxy=${APT_PROXY:-}
image=/var/lib/vz/images/cloud/debian-13-generic-amd64.qcow2
ip=10.91.0.200
key=/root/.ssh/id_ed25519.pub
ssh_vm() { ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@$ip" "$@"; }

qm status "$vmid" >/dev/null 2>&1 && { echo "VM $vmid existiert bereits" >&2; exit 1; }
qm create "$vmid" --name "freehold-e2e-base-$vmid" --memory 4096 --cores 2 --cpu host \
	--net0 virtio,bridge=vmbr1 --scsihw virtio-scsi-single --serial0 socket --vga serial0 --agent 0
qm importdisk "$vmid" "$image" local-lvm >/dev/null
qm set "$vmid" --scsi0 "local-lvm:vm-$vmid-disk-0,discard=on" --boot order=scsi0 \
	--ide2 local-lvm:cloudinit --ciuser root --sshkeys "$key" \
	--ipconfig0 "ip=$ip/24,gw=10.91.0.1" --nameserver 9.9.9.9 >/dev/null
qm resize "$vmid" scsi0 12G
qm start "$vmid"
until ssh_vm true 2>/dev/null; do sleep 3; done
ssh_vm "set -e
	cloud-init status --wait >/dev/null || true
	if [ -n '$proxy' ]; then echo 'Acquire::http::Proxy \"$proxy\";' > /etc/apt/apt.conf.d/00proxy; fi"
ssh_vm 'set -e
	sed -i "s/^Components: main$/Components: main contrib/" /etc/apt/sources.list.d/debian.sources
	apt-get update -qq
	DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -qq -y >/dev/null
	DEBIAN_FRONTEND=noninteractive apt-get install -qq -y linux-headers-amd64 zfs-dkms zfsutils-linux >/dev/null
	modprobe zfs && zfs version | head -1
	cloud-init clean --logs --machine-id
	poweroff' || true
while [ "$(qm status "$vmid" | cut -d' ' -f2)" != stopped ]; do sleep 2; done
qm template "$vmid"
echo "Vorlage $vmid fertig"
