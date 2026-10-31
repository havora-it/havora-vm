#!/bin/sh
# Szenario Wiederherstellung (ADR 0025) auf dem Proxmox der Sandbox, als root
# auf dem Proxmox-Host. Zwei frische VMs aus der Vorlage (Debian 13 mit ZFS):
# Quelle (Havora-Server, Ersatz für den Installer: recovery/quelle-einrichten.sh)
# und Backupziel (bashclub-zsync aus dem bashclub-Repo).
#
#   1. Quelle: tests/vm/recovery.sh (Ausdruck, verify, rotate-key, rebind …),
#      Neustart (recovery-reboot.sh).
#   2. Rettungssystem: Platte der Quelle an das (noch leere) Backupziel,
#      tests/vm/recovery-rescue.sh: nur ZFS und der Ausdruck; Platte zurück.
#   3. Backupziel: tests/vm/recovery-zsync.sh (Erstreplikation, rotate-key,
#      key_change block/rename/transfer, WARN „Replikat noch mit altem
#      Schlüssel“, auf dem Ziel lädt nur der neue Schlüssel).
#   4. Backupziel: tests/vm/recovery-restore.sh (kunden/restore-aus-backup.md
#      Schritt für Schritt), danach Neustart der Quelle (recovery-reboot.sh).
#
# Aufruf: run-recovery.sh <eingabe> [--keep]
#   <eingabe> aus recovery/eingabe.sh (Pakete havora-core/-host, Testskripte)
#   VMID_SRC/IP_SRC (9283, 10.91.0.183), VMID_DST/IP_DST (9293, 10.91.0.193),
#   TEMPLATE (9201), TANG (10.91.0.20, Tang des Dienstleisters auf der Infra-VM),
#   ZSYNC_APT (https://apt.bashclub.org/testing; …/release für den Release-Kanal)
set -eu
in=$(cd "$1" && pwd)
keep=${2:-}
vmid_src=${VMID_SRC:-9283}
ip_src=${IP_SRC:-10.91.0.183}
vmid_dst=${VMID_DST:-9293}
ip_dst=${IP_DST:-10.91.0.193}
template=${TEMPLATE:-9201}
tang=${TANG:-10.91.0.20}
zsync_apt=${ZSYNC_APT:-https://apt.bashclub.org/testing}
log=$in/lauf-$(date +%Y%m%d-%H%M).log
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
# shellcheck disable=SC2086,SC2029 # Befehle laufen auf der VM
on() { ip=$1; shift; ssh $ssh_opts "root@$ip" "$@"; }
wait_ssh() { i=0; until on "$1" true 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || { echo "$1 nicht erreichbar" >&2; exit 1; }; sleep 3; done; }
say() { echo "### $*" | tee -a "$log"; }
step() { "$@" 2>&1 | tee -a "$log" || true; }
cleanup() {
	[ "$keep" = --keep ] && { echo "VMs bleiben: $vmid_src ($ip_src), $vmid_dst ($ip_dst)"; return; }
	for v in $vmid_src $vmid_dst; do qm stop "$v" >/dev/null 2>&1 || true; qm destroy "$v" --purge >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

create_vm() {
	qm status "$1" >/dev/null 2>&1 && { echo "VM $1 existiert bereits" >&2; exit 1; }
	qm clone "$template" "$1" --name "havora-recovery-$1" >/dev/null
	qm set "$1" --ipconfig0 "ip=$2/24,gw=10.91.0.1" --scsi1 local-lvm:8,discard=on >/dev/null
	qm start "$1"
}
create_vm "$vmid_src" "$ip_src"
create_vm "$vmid_dst" "$ip_dst"
wait_ssh "$ip_src"
wait_ssh "$ip_dst"
for ip in $ip_src $ip_dst; do
	# shellcheck disable=SC2086
	on "$ip" "cloud-init status --wait >/dev/null 2>&1 || true; mkdir -p /root/in" && scp -q $ssh_opts "$in"/*.deb "$in"/*.sh "root@$ip:/root/in/"
done

say "1. Quelle: Einrichtung und recovery.sh"
step on "$ip_src" "sh /root/in/quelle-einrichten.sh /root/in"
step on "$ip_src" "sh /root/in/recovery.sh $tang 7500"
sed -n 's/^ZFS \([0-9a-f]\{64\}\)$/\1/p' "$log" | tail -1 >"$in/schluessel"
[ -s "$in/schluessel" ] || { echo "kein Schlüssel aus recovery.sh" | tee -a "$log"; exit 1; }
on "$ip_src" "echo 'rettung ok' >/var/lib/havora/rettung-marke && sync"
on "$ip_src" reboot || true
sleep 10
wait_ssh "$ip_src"
step on "$ip_src" "sh /root/in/recovery-reboot.sh"

say "2. Rettungssystem: nur ZFS und der Ausdruck"
qm shutdown "$vmid_src" --timeout 120
qm shutdown "$vmid_dst" --timeout 120
qm disk move "$vmid_src" scsi1 --target-vmid "$vmid_dst" --target-disk scsi2 >/dev/null
qm start "$vmid_dst"
wait_ssh "$ip_dst"
# shellcheck disable=SC2086
scp -q $ssh_opts "$in/schluessel" "root@$ip_dst:/root/in/schluessel"
step on "$ip_dst" "sh /root/in/recovery-rescue.sh rpool /root/in/schluessel; rm -f /root/in/schluessel"
qm shutdown "$vmid_dst" --timeout 120
qm disk move "$vmid_dst" scsi2 --target-vmid "$vmid_src" --target-disk scsi1 >/dev/null
qm start "$vmid_src"
qm start "$vmid_dst"
wait_ssh "$ip_src"
wait_ssh "$ip_dst"
step on "$ip_src" "sh /root/in/recovery-reboot.sh"

say "3. Backupziel: bashclub-zsync ($zsync_apt) und rotate-key"
on "$ip_dst" "set -e
	export DEBIAN_FRONTEND=noninteractive
	apt-get install -qq -y wget gpg poppler-utils >/dev/null
	wget -qO- https://apt.bashclub.org/gpg/bashclub.pub | gpg --dearmor >/usr/share/keyrings/bashclub-archive-keyring.gpg
	printf 'Types: deb\nURIs: %s\nSuites: trixie\nComponents: main\nSigned-By: /usr/share/keyrings/bashclub-archive-keyring.gpg\n' '$zsync_apt' >/etc/apt/sources.list.d/bashclub.sources
	apt-get update -qq
	apt-get install -qq -y bashclub-zsync >/dev/null
	zpool create -f -O mountpoint=/tank tank /dev/sdb
	[ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519" 2>&1 | tail -3 | tee -a "$log"
on "$ip_dst" cat /root/.ssh/id_ed25519.pub | on "$ip_src" "cat >>/root/.ssh/authorized_keys"
on "$ip_dst" "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@$ip_src true"
# shellcheck disable=SC2086
scp -q $ssh_opts "$in/schluessel" "root@$ip_dst:/root/in/schluessel"
step on "$ip_dst" "bash /root/in/recovery-zsync.sh $ip_src /root/in/schluessel; rm -f /root/in/schluessel"

say "4. Restore nach kunden/restore-aus-backup.md"
step on "$ip_dst" "bash /root/in/recovery-restore.sh $ip_src"
on "$ip_src" reboot || true
sleep 10
wait_ssh "$ip_src"
step on "$ip_src" "sh /root/in/recovery-reboot.sh"

rm -f "$in/schluessel"
errors=$(grep -c '^FEHLER' "$log" || true)
oks=$(grep -c '^OK' "$log" || true)
say "Ergebnis: $oks OK, $errors Fehler (Log: $log)"
[ "$errors" -eq 0 ]
