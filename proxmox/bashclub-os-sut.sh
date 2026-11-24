#!/bin/sh
# Testserver mit bashclub OS statt Debian-Vorlage: frische VM, unbeaufsichtigte
# Installation aus der aktuellen testing-ISO (Root auf ZFS in rpool, ZBM,
# Boot Environments, bashclub-updates), danach Start von der Platte. Als
# root auf dem Proxmox-Host (wie run-s1.sh).
#
# Aufruf: bashclub-os-sut.sh <vmid> <ip> <mac>
#   Zugang für root: Schlüssel /root/.ssh/id_ed25519.pub des Proxmox-Hosts
#   ISO_URL: andere ISO (Standard: testing, latest)
#   PORT: Port des HTTP-Servers für die Antwortdatei (Standard 8097)
#   MEMORY, DISK: Arbeitsspeicher in MiB (Standard 6144) und Größe der
#     Systemplatte in GiB (Standard 20)
#   INSTALL_TIMEOUT: höchstens so viele Minuten auf das Ende der
#     Installation warten (Standard 30; auf einem ausgelasteten Host
#     reichten 10 nicht)
set -eu
vmid=$1
ip=$2
mac=$3
host=10.91.0.1
port=${PORT:-8097}
iso=/var/lib/vz/template/iso/bashclub-os-e2e.iso
url=${ISO_URL:-https://repo.bashclub.org/iso/testing/bashclub-os-trixie-latest-amd64.iso}
work=$(mktemp -d /var/tmp/bashclub-os-sut.XXXXXX)
httpd=""
cleanup() {
	[ -z "$httpd" ] || kill "$httpd" 2>/dev/null || true
	umount "$work/mnt" 2>/dev/null || true
	rm -r "$work"
}
trap cleanup EXIT

# Nur neu laden, wenn die ISO auf dem Server neuer ist
if [ -f "$iso" ]; then
	curl -fsSL -z "$iso" -o "$iso" "$url"
else
	curl -fsSL -o "$iso" "$url"
fi
mkdir "$work/mnt" "$work/www"
mount -o loop,ro "$iso" "$work/mnt"
cp "$work/mnt/live/vmlinuz" "$work/mnt/live/initrd.img" "$work/"
umount "$work/mnt"

# Antwortdatei: eine Platte, feste Adresse auf der MAC, Zugang für root per
# Schlüssel; Updates ohne automatischen Neustart (Neustarts steuert der Test)
cat >"$work/www/install.yaml" <<Y
version: 1
hostname: havora-e2e
updates: {auto: true, reboot: never}
ssh_authorized_keys: ["$(cat /root/.ssh/id_ed25519.pub)"]
mirror: http://10.91.0.20:3142/deb.debian.org/debian
network: {dhcp: false, mac: '$mac', address: $ip/24, gateway: $host, dns: [9.9.9.9]}
pools:
  - {name: rpool, boot: true, layout: single, disks: [/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1]}
Y
python3 -m http.server -b "$host" -d "$work/www" "$port" >/dev/null 2>&1 &
httpd=$!

if qm status "$vmid" >/dev/null 2>&1; then
	qm stop "$vmid" >/dev/null 2>&1 || true
	qm destroy "$vmid" --purge >/dev/null
fi
cmdline="boot=live components noprompt locales=de_DE.UTF-8 keyboard-layouts=de console=ttyS0,115200 console=tty0 bashclub.config=http://$host:$port/install.yaml"
qm create "$vmid" --name havora-e2e-bashclub-os --memory "${MEMORY:-6144}" --cores 4 --cpu host --machine q35 --bios ovmf \
	--efidisk0 ${STORAGE:-local-lvm}:1,efitype=4m,pre-enrolled-keys=0 --scsihw virtio-scsi-single \
	--net0 "virtio=$mac,bridge=vmbr1" --serial0 socket --scsi1 "${STORAGE:-local-lvm}:${DISK:-20},discard=on" \
	--watchdog model=i6300esb,action=reset \
	--ide2 "local:iso/$(basename "$iso"),media=cdrom" --boot "order=ide2;scsi1" >/dev/null
qm set "$vmid" --args "-kernel $work/vmlinuz -initrd $work/initrd.img -append '$cmdline'" >/dev/null
qm start "$vmid"
# Der Installer schaltet am Ende aus
timeout_min=${INSTALL_TIMEOUT:-30}
for _ in $(seq $((timeout_min * 12))); do
	[ "$(qm status "$vmid" | cut -d' ' -f2)" = stopped ] && break
	sleep 5
done
[ "$(qm status "$vmid" | cut -d' ' -f2)" = stopped ] || { echo "Installation nicht fertig ($timeout_min min)" >&2; exit 1; }
qm set "$vmid" --delete args >/dev/null
qm set "$vmid" --ide2 none,media=cdrom --boot "order=scsi1" >/dev/null
qm start "$vmid"
echo "bashclub OS installiert: VM $vmid, $ip ($(basename "$iso"))"
