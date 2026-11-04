#!/bin/sh
# Windows-11-Client als Test-VM auf dem Proxmox der Sandbox (als root dort):
# unbeaufsichtigte Installation von der Original-ISO mit autounattend.xml auf
# einer zusätzlichen ISO (windows/), UEFI mit Secure Boot und TPM 2.0, SATA
# und e1000e (Setup braucht keine Treiber), danach VirtIO-Gastwerkzeuge mit
# qemu-guest-agent von der virtio-win-ISO (fedorapeople) für die Steuerung
# per qm guest exec. Feste IPv4, DNS auf den Testserver.
#
# Keine Aktivierung und keine Umgehung: Der Installationsschlüssel wählt nur
# die Edition (generischer Schlüssel von Microsoft für Pro, aktiviert nicht);
# für Domänenbeitritt und GPO reicht ein nicht aktiviertes Pro bzw. eine
# Enterprise-Evaluation (EDITION, INSTALL_KEY leer).
#
# Aufruf: windows-vm.sh <vmid> <ip/prefix> <gateway> <dns> [name]
#   WIN_ISO: ISO im Speicher local (Vorgabe: neueste Windows11*.iso)
#   VIRTIO_ISO: virtio-win.iso im Speicher local (fehlt: wird geladen)
#   EDITION (Vorgabe "Windows 11 Pro"), INSTALL_KEY, LOCALE (de-DE)
#   ADMIN_USER (havora), ADMIN_PASSWORD (Vorgabe: zufällig, steht in
#     /root/windows-<vmid>.passwort), MAC, BRIDGE (vmbr1), STORAGE (local-lvm)
#   INSTALL_TIMEOUT: Minuten bis zum fertigen ersten Start (Vorgabe 90)
# Ergebnis: VM läuft, Gastagent antwortet, C:\havora-setup.done existiert.
# Löschen: qm stop <vmid>; qm destroy <vmid> --purge
set -eu
vmid=$1
cidr=$2
gateway=$3
dns=$4
name=${5:-havora-win11-$vmid}
here=$(cd "$(dirname "$0")" && pwd)
isodir=/var/lib/vz/template/iso
# shellcheck disable=SC2012
win_iso=${WIN_ISO:-$(cd "$isodir" && ls -t Windows11*.iso 2>/dev/null | head -1)}
[ -n "$win_iso" ] && [ -f "$isodir/$win_iso" ] || { echo "Windows-ISO fehlt in $isodir" >&2; exit 1; }
virtio_iso=${VIRTIO_ISO:-virtio-win.iso}
edition=${EDITION:-Windows 11 Pro}
# Generischer Installationsschlüssel für Windows 11 Pro (Microsoft, aktiviert nicht)
key=${INSTALL_KEY-VK7JG-NPHTM-C97JM-9MPGT-3V66T}
locale=${LOCALE:-de-DE}
user=${ADMIN_USER:-havora}
password=${ADMIN_PASSWORD:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16)Aa1!}
mac=${MAC:-$(printf '52:54:00:93:%02x:%02x' $((vmid / 100 % 256)) $((vmid % 100)))}
bridge=${BRIDGE:-vmbr1}
storage=${STORAGE:-local-lvm}
timeout=${INSTALL_TIMEOUT:-90}
ip=${cidr%/*}
prefix=${cidr#*/}
group=Administrators
[ "$locale" = de-DE ] && group=Administratoren

if qm status "$vmid" >/dev/null 2>&1; then
	echo "VM $vmid existiert schon" >&2
	exit 1
fi
if [ ! -f "$isodir/$virtio_iso" ]; then
	echo "lade virtio-win.iso (fedorapeople, stable)"
	curl -fsSL -o "$isodir/$virtio_iso.part" \
		https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso
	mv "$isodir/$virtio_iso.part" "$isodir/$virtio_iso"
fi

answer=$isodir/havora-answer-$vmid.iso
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
esc() { printf '%s' "$1" | sed 's/[&|\\]/\\&/g'; }
sed -e "s|@LOCALE@|$locale|g" -e "s|@EDITION@|$(esc "$edition")|g" -e "s|@INSTALL_KEY@|$key|g" \
	-e "s|@COMPUTERNAME@|$(printf '%s' "$name" | cut -c1-15)|g" -e "s|@ADMIN_USER@|$user|g" \
	-e "s|@ADMIN_GROUP@|$group|g" -e "s|@ADMIN_PASSWORD@|$(esc "$password")|g" \
	"$here/windows/autounattend.xml.in" >"$work/autounattend.xml"
if [ -z "$key" ]; then
	# Evaluation: ohne ProductKey
	sed -i '/<ProductKey>/d' "$work/autounattend.xml"
fi
sed -e "s|@IP@|$ip|g" -e "s|@PREFIX@|$prefix|g" -e "s|@GATEWAY@|$gateway|g" -e "s|@DNS@|$dns|g" \
	"$here/windows/havora-setup.ps1.in" >"$work/havora-setup.ps1"
genisoimage -quiet -J -r -V HAVORA -o "$answer" "$work/autounattend.xml" "$work/havora-setup.ps1"
umask 077
printf '%s\n' "$password" >"/root/windows-$vmid.passwort"

qm create "$vmid" --name "$name" --ostype win11 --machine q35 --bios ovmf --cpu host --cores 2 \
	--memory 4096 --agent enabled=1 --scsihw virtio-scsi-single \
	--efidisk0 "$storage:1,efitype=4m,pre-enrolled-keys=1" --tpmstate0 "$storage:1,version=v2.0" \
	--sata0 "$storage:64" --ide2 "local:iso/$win_iso,media=cdrom" --ide0 "local:iso/havora-answer-$vmid.iso,media=cdrom" \
	--ide1 "local:iso/$virtio_iso,media=cdrom" --net0 "e1000e,bridge=$bridge,macaddr=$mac" \
	--boot "order=ide2;sata0" >/dev/null
qm start "$vmid"
# „Press any key to boot from CD or DVD“: einige Male Enter senden, nur in
# den ersten 10 s. Später trifft Enter im Setup „Abbrechen“ (Rückfrage
# „Möchten Sie die Aktion wirklich beenden?“, Installation hängt; gesehen
# 2026-11-04 bei schnellem Start mit 25 s)
i=0
while [ $i -lt 10 ]; do
	sleep 1
	qm sendkey "$vmid" ret >/dev/null 2>&1 || true
	i=$((i + 1))
done
echo "VM $vmid ($name, $ip): Installation läuft (höchstens $timeout min)"
end=$(($(date +%s) + timeout * 60))
while [ "$(date +%s)" -lt "$end" ]; do
	if qm guest cmd "$vmid" ping >/dev/null 2>&1 &&
		qm guest exec "$vmid" --timeout 30 -- cmd /c type 'C:\havora-setup.done' 2>/dev/null | grep -q '"exitcode" : 0'; then
		echo "VM $vmid bereit (Gastagent, C:\\havora-setup.done)"
		qm set "$vmid" --ide0 none,media=cdrom --ide2 none,media=cdrom --boot order=sata0 >/dev/null
		rm -f "$answer"
		exit 0
	fi
	sleep 30
done
echo "VM $vmid: Installation nach $timeout min nicht fertig" >&2
exit 1
