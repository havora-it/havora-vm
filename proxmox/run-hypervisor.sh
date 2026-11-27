#!/bin/sh
# ssh_opts wird bewusst aufgeteilt, Befehle für die Gegenseite bewusst
# lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Szenario Hypervisor-Modus (ADR 0043): VM aus dem Havora-Cloud-Image
# (image/build.sh) mit NoCloud-Laufwerk (cloud-init), zweiter Platte als
# Datenplatte (ext4 → /srv/hv), Antwortdatei per write_files, erstes
# havora apply aus runcmd. Prüft Einhängepunkte, Status, Snapshot-Hook
# (Attrappe type command, dazu der Proxmox-Client gegen die API dieses
# Hosts mit falschem Token: nur Verbindung, Zertifikat und Fehlermeldung,
# keine Rechte), APT-Hook, Neustart und den Start ohne Datenplatte. Danach
# VM und Seed löschen (--keep: behalten). Als root auf dem Proxmox-Host,
# unter der gemeinsamen Sperre:
#   flock -n /run/havora-e2e-vm.lock sh run-hypervisor.sh <image.qcow2> [--keep]
#   VMID, IP, MAC: Test-VM (Vorgabe 9496, 10.91.0.196)
#   OUT: Ergebnisverzeichnis (Vorgabe /root/hv-e2e-<VMID>), darin ergebnis.txt
set -u
image=$(readlink -f "$1")
keep=${2:-}
here=$(cd "$(dirname "$0")" && pwd)
vmid=${VMID:-9496}
ip=${IP:-10.91.0.196}
mac=${MAC:-52:54:00:91:01:96}
out=${OUT:-/root/hv-e2e-$vmid}
seed=/var/lib/vz/template/iso/havora-e2e-$vmid-seed.iso
proxy=http://10.91.0.20:3142
failed=0
mkdir -p "$out"
result=$out/ergebnis.txt
: >"$result"

ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
sut() { timeout 600 ssh $ssh_opts "root@$ip" "cd /; $*"; }
say() { echo "$*" | tee -a "$result"; }
check() {
	name=$1
	shift
	if "$@" >"$out/check.txt" 2>&1; then
		say "OK     $name"
	else
		say "FEHLER $name"
		tail -n 12 "$out/check.txt" | sed 's/^/       /' | tee -a "$result"
		failed=$((failed + 1))
	fi
}
pool() { lvs --noheadings -o data_percent pve/data | tr -d ' ' | cut -d. -f1; }
# Thin-Pool ≥ 90 %: sofort abbrechen und die VM löschen (AGENT-REGELN)
pool_guard() {
	if [ "$(pool)" -ge 90 ]; then
		say "FEHLER Thin-Pool $(pool) % ≥ 90 %: Abbruch"
		cleanup
		exit 1
	fi
}
cleanup() {
	if [ "$keep" != --keep ]; then
		qm stop "$vmid" --skiplock 1 >/dev/null 2>&1
		qm destroy "$vmid" --purge 1 >/dev/null 2>&1
		rm -f "$seed"
	fi
}
wait_ssh() {
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}

[ -r "$image" ] || { say "FEHLER Image $1 fehlt"; exit 1; }
if qm status "$vmid" >/dev/null 2>&1; then say "FEHLER VM $vmid gibt es schon"; exit 1; fi
if [ "$(pool)" -gt 75 ]; then say "FEHLER Thin-Pool $(pool) % > 75 %: nicht gestartet"; exit 1; fi
say "== Image $(basename "$image"), VM $vmid ($ip), Thin-Pool $(pool) %"

# --- NoCloud-Laufwerk -------------------------------------------------------------
key=$(cat /root/.ssh/id_ed25519.pub 2>/dev/null || cat /root/.ssh/id_rsa.pub)
seeddir=$out/seed
rm -rf "$seeddir"
mkdir -p "$seeddir"
printf 'instance-id: havora-e2e-%s-%s\nlocal-hostname: havora-e2e\n' "$vmid" "$(date +%s)" >"$seeddir/meta-data"
cat >"$seeddir/network-config" <<N
version: 2
ethernets:
  e2e:
    match: {macaddress: "$mac"}
    addresses: [$ip/24]
    routes: [{to: default, via: 10.91.0.1}]
    nameservers: {addresses: [9.9.9.9]}
N
indent() { sed 's/^/      /' "$1"; }
cat >"$seeddir/user-data" <<U
#cloud-config
disable_root: false
ssh_authorized_keys: ["$key"]
fs_setup:
  - {label: havora-data, filesystem: ext4, device: /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1, partition: none, overwrite: false}
mounts:
  - [LABEL=havora-data, /srv/hv, ext4, "defaults,nofail,x-systemd.device-timeout=30s", "0", "2"]
write_files:
  - path: /etc/apt/apt.conf.d/00e2e-proxy
    content: 'Acquire::http::Proxy "$proxy";'
  - path: /usr/local/sbin/e2e-snapshot-hook
    permissions: "0755"
    content: |
$(indent "$here/hypervisor/e2e-snapshot-hook.sh")
  - path: /run/havora-seed/havora.yaml
    permissions: "0600"
    content: |
$(sed "s|__SSH_KEY__|$key|" "$here/hypervisor/havora.yaml" | sed 's/^/      /')
  - path: /run/havora-seed/secrets.yaml
    permissions: "0600"
    content: |
      hypervisor_snapshot_token: "e2e-attrappe"
      e2e_tsig: "e2e-attrappe-tsig"
runcmd:
  # NO_COLOR=1 gegen den Abbruch von tput unter TERM=vt220 (freehold-core#151)
  - [sh, -c, "export NO_COLOR=1; /usr/libexec/havora/hypervisor-setup >/root/setup.log 2>&1; echo \$? >/root/setup.rc"]
  - [sh, -c, "export NO_COLOR=1; havora apply >/root/apply-first.log 2>&1; echo \$? >/root/apply-first.rc"]
U
genisoimage -quiet -output "$seed" -volid cidata -joliet -rock "$seeddir/user-data" "$seeddir/meta-data" \
	"$seeddir/network-config" || { say "FEHLER Seed-ISO"; exit 1; }
rm -rf "$seeddir"

# --- VM ----------------------------------------------------------------------------
trap cleanup EXIT
qm create "$vmid" --name havora-e2e-hypervisor --memory 4096 --cores 2 --cpu host \
	--net0 "virtio=$mac,bridge=vmbr1" --scsihw virtio-scsi-single --agent 1 --serial0 socket \
	--scsi0 "local-lvm:0,import-from=$image,discard=on" \
	--scsi1 "local-lvm:8,discard=on" \
	--ide2 "local:iso/$(basename "$seed"),media=cdrom" --boot order=scsi0 >/dev/null ||
	{ say "FEHLER qm create"; exit 1; }
qm resize "$vmid" scsi0 8G >/dev/null
qm start "$vmid" >/dev/null || { say "FEHLER qm start"; exit 1; }
wait_ssh || { say "FEHLER SSH nicht erreichbar"; exit 1; }
pool_guard
check "cloud-init fertig (≤ 15 min)" sut "timeout 900 cloud-init status --wait >/dev/null; cloud-init status | grep -q 'status: done'"
check "hypervisor-setup (Bind-Mount, Seed übernommen und gelöscht)" sut "test \"\$(cat /root/setup.rc)\" = 0 && test ! -e /run/havora-seed && stat -c %a /var/lib/havora/secrets.yaml | grep -qx 600"
check "erstes havora apply aus runcmd" sut "test \"\$(cat /root/apply-first.rc)\" = 0 || { tail -20 /root/apply-first.log; false; }"
check "Datenplatte ext4 unter /srv/hv, /var/lib/havora darauf" sut "findmnt -no FSTYPE,SOURCE /srv/hv | grep -q '^ext4' && findmnt -no SOURCE /var/lib/havora | grep -q '/havora\]'"
check "Root gewachsen (growpart)" sut "test \$(df -BG --output=size / | tail -1 | tr -dc 0-9) -ge 7"
check "kein ZFS im Image" sut "! dpkg-query -W -f '\${Status}' openzfs-zfsutils zfsutils-linux 2>/dev/null | grep -q 'install ok'"
check "havora-unlock prüft nur die Datenplatte" sut "systemctl is-active havora-unlock.service && journalctl -b -u havora-unlock --no-pager | grep -q 'Datenplatte eingehängt'"
check "update.conf: STORAGE=hypervisor, Hook command, kein Token" sut "grep -qx STORAGE=hypervisor /etc/havora/update.conf && grep -qx SNAPSHOT_HOOK=command /etc/havora/update.conf && ! grep -q e2e-attrappe /etc/havora/update.conf"
check "keine ZFS-Dateien (ARC), kein havora-snapshot.timer" sut "test ! -e /etc/modprobe.d/havora-zfs.conf && ! systemctl is-enabled havora-snapshot.timer"
check "havora validate" sut "havora validate"
check "apply -n leer (idempotent)" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
check "Status: Daten, Backup, Snapshot-Hook OK (übrige Zeilen siehe unten)" sut "havora status --checkmk >/root/status.txt; for n in Daten Backup Snapshot-Hook; do grep -q \"^0 \\\"Havora \$n\\\"\" /root/status.txt || { grep \"Havora \$n\" /root/status.txt; exit 1; }; done"
sut "grep -E '^[123] ' /root/status.txt" | sed 's/^/       Status: /' | tee -a "$result"
pool_guard

say "== Snapshot-Hook"
check "havora snapshot manuell → Hook create" sut "havora snapshot manuell | grep -q '^Snapshot hv-manuell-' && grep -q '^hv-manuell-' /var/lib/e2e-snapshot-hook/list && grep -q 'token=gesetzt' /var/log/e2e-snapshot-hook.log"
# APT-Hook ohne Netz: kleines lokales Paket installieren und entfernen (zwei dpkg-Läufe)
check "APT-Hook: Snapshot vor dpkg" sut "n=\$(grep -c ' create hv-apt-' /var/log/e2e-snapshot-hook.log 2>/dev/null); mkdir -p /root/e2e-deb/DEBIAN && printf 'Package: havora-e2e-dummy\\nVersion: 1\\nArchitecture: all\\nMaintainer: e2e <e2e@example.org>\\nDescription: E2E\\n' >/root/e2e-deb/DEBIAN/control && dpkg-deb -b /root/e2e-deb /root/e2e-dummy.deb >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get -qq -y install /root/e2e-dummy.deb >/dev/null && apt-get -qq -y remove havora-e2e-dummy >/dev/null && test \"\$(grep -c ' create hv-apt-' /var/log/e2e-snapshot-hook.log)\" -ge \"\$((\${n:-0} + 2))\""
check "Aufräumen: höchstens keep (2) eigene" sut "havora snapshot manuell >/dev/null && havora snapshot manuell >/dev/null && test \"\$(grep -c '^hv-' /var/lib/e2e-snapshot-hook/list)\" -le 2"
check "snapshot list zeigt die Snapshots des Hypervisors" sut "havora snapshot list | grep -q hv-manuell-"
check "snapshot auto ohne Wirkung" sut "havora snapshot auto | grep -q 'plant der Hypervisor'"
check "ZFS-Befehle brechen mit Hinweis ab (module purge)" sut "havora module purge oidctest -n 2>&1 | grep -q 'nur mit ZFS'"
# Proxmox-Client gegen diesen Host: falscher Token, nur Fehlerweg (keine Rechte nötig)
fp=$(openssl x509 -in /etc/pve/local/pve-ssl.pem -noout -fingerprint -sha256 | cut -d= -f2)
scp $ssh_opts -q "$here/hypervisor/pve-check.py" "root@$ip:/root/pve-check.py"
check "Proxmox-API: richtiger Fingerabdruck, falscher Token → HTTP 401, Token nicht im Text" sut "python3 /root/pve-check.py '$fp' $vmid | tee /dev/stderr | grep -q 'HTTP 401'"
check "Proxmox-API: falscher Fingerabdruck abgewiesen" sut "python3 /root/pve-check.py '00:$(echo "$fp" | cut -d: -f2-)' $vmid | grep -q 'passt nicht zu fingerprint'"
pool_guard

say "== Neustart"
sut "systemctl reboot" >/dev/null 2>&1
sleep 20
wait_ssh || say "FEHLER SSH nach Neustart"
check "nach Neustart: Datenplatte, havora-unlock, apply -n leer" sut "timeout 300 sh -c 'until systemctl is-active -q havora-unlock.service; do sleep 5; done'; findmnt /srv/hv >/dev/null && findmnt /var/lib/havora >/dev/null && havora apply -n | grep -qx 'Keine Änderungen.'"
check "nach Neustart: Status Daten OK" sut "havora status --checkmk | grep -q '^0 \"Havora Daten\"'"

say "== Start ohne Datenplatte"
qm shutdown "$vmid" --timeout 120 >/dev/null 2>&1 || qm stop "$vmid" >/dev/null
data=$(qm config "$vmid" | sed -n 's/^scsi1: \([^,]*\),.*/\1/p')
qm set "$vmid" --delete scsi1 >/dev/null
qm start "$vmid" >/dev/null
wait_ssh || say "FEHLER SSH ohne Datenplatte (nofail?)"
check "ohne Datenplatte: SSH erreichbar, havora-unlock gescheitert mit Hinweis, Status CRIT" sut "! findmnt /srv/hv >/dev/null && ! systemctl is-active -q havora-unlock.service && grep -q 'Datenplatte nicht eingehängt' /run/motd.d/havora-unlock && havora status --checkmk | grep -q '^2 \"Havora Daten\"'"
qm shutdown "$vmid" --timeout 120 >/dev/null 2>&1 || qm stop "$vmid" >/dev/null
qm set "$vmid" --scsi1 "$data,discard=on" >/dev/null
qm start "$vmid" >/dev/null
wait_ssh || say "FEHLER SSH nach Wiederanschluss"
check "Datenplatte wieder da: Daten OK, apply -n leer" sut "timeout 300 sh -c 'until systemctl is-active -q havora-unlock.service; do sleep 5; done'; havora status --checkmk | grep -q '^0 \"Havora Daten\"' && havora apply -n | grep -qx 'Keine Änderungen.'"
pool_guard

say "== Ergebnis: $failed Fehler (Thin-Pool $(pool) %)"
[ "$failed" -eq 0 ]
