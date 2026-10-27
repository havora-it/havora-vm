#!/bin/sh
# ssh_opts wird bewusst aufgeteilt, Befehle für die Gegenseite bewusst
# lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Szenario S1 (Teile) und S10 (Teile) auf dem Proxmox der Sandbox, als root
# auf dem Proxmox-Host. Neue VM aus der Vorlage, Pakete und Antwortdatei aus
# <eingabe>, Prüfungen, danach VM löschen (--keep: behalten).
#
# Aufruf: run-s1.sh <eingabe-verzeichnis> [--keep | --stop-after-s10]
# <eingabe>: *.deb, havora.yaml, secrets.yaml, sut-prepare.sh, mssntp.py
#   (BASE=bashclub-os: zusätzlich bashclub-os-sut.sh)
# BASE=bashclub-os: Testserver aus der bashclub-OS-ISO statt aus der Vorlage
# (Root auf ZFS, rpool vom Installer, OS-Updates über bashclub-updates)
# VMID, IP, MAC: andere Test-VM, z. B. wenn parallel ein zweiter Lauf läuft
set -u
input=$1
keep=${2:-}
template=${TEMPLATE:-9201}
vmid=${VMID:-9210}
ip=${IP:-10.91.0.110}
mac=${MAC:-52:54:00:91:01:10}
infra=10.91.0.20
failed=0
# Je Test-VM eigene Dateien, falls ein zweiter Lauf parallel läuft
out=/tmp/e2e-$vmid

ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
# Jeder Aufruf höchstens 15 min (Image-Download, Provisionierung)
sut() { timeout 900 ssh $ssh_opts "root@$ip" "cd /; $*"; }
infra() { timeout 900 ssh $ssh_opts "debian@$infra" "$@"; }
check() {
	name=$1
	shift
	if "$@" >"$out-check.txt" 2>&1; then
		echo "OK     $name"
	else
		echo "FEHLER $name"
		sed 's/^/       /' "$out-check.txt" | tail -5
		failed=$((failed + 1))
	fi
}
wait_sut() {
	sleep 15
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
wait_dc() { sut "timeout ${1:-240} sh -c 'until systemctl --user -M hv-identity@ is-active -q samba-dc.service; do sleep 5; done'"; }

base=${BASE:-debian}
if [ "$base" = bashclub-os ]; then
	echo "== VM $vmid mit bashclub OS aus der ISO"
	sh "$input/bashclub-os-sut.sh" "$vmid" "$ip" "$mac" || { echo "Installation gescheitert"; exit 1; }
else
	echo "== VM $vmid aus Vorlage $template"
	# Rest eines früheren Laufs (--keep): erst stoppen, sonst scheitert destroy
	if qm status "$vmid" >/dev/null 2>&1; then
		qm stop "$vmid" >/dev/null 2>&1
		qm destroy "$vmid" --purge >/dev/null || { echo "VM $vmid lässt sich nicht löschen"; exit 1; }
	fi
	qm clone "$template" "$vmid" --name havora-e2e-s1 >/dev/null || { echo "Klonen gescheitert"; exit 1; }
	qm set "$vmid" --ipconfig0 "ip=$ip/24,gw=10.91.0.1" --memory 6144 --cores 4 \
		--scsi1 local-lvm:20,discard=on >/dev/null || exit 1
	qm start "$vmid" || exit 1
fi
wait_sut || { echo "Testserver nicht erreichbar"; exit 1; }

thp=$(infra "sudo tang-show-keys" | head -1)
scp $ssh_opts -q "$input/mssntp.py" "debian@$infra:/tmp/mssntp.py"
disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
scp $ssh_opts -q "$input"/*.deb "$input/havora.yaml" "$input/secrets.yaml" "$input/sut-prepare.sh" "root@$ip:/root/"
check "Installer-Ersatz (Pool, Tang, Test-Registry)" sut "sh /root/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
check "Pakete installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/*.deb"
# Ohne Grundlage sind alle weiteren Prüfungen wertlos
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }
sut "sed -i 's/__TANG_THP__/$thp/' /root/havora.yaml && install -m 0600 /root/havora.yaml /root/secrets.yaml /var/lib/havora/"

echo "== S1: Installation aus Antwortdatei"
check "havora validate" sut "havora validate"
check "havora apply (Exit-Code 0)" sut "havora apply"
check "Idempotenz: apply -n leer" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
check "Status: nichts WARN/CRIT" sut "! /usr/lib/check_mk_agent/local/havora | grep -E '^[123] '"

if [ "$base" = bashclub-os ]; then
	echo "== S1: OS-Updates über bashclub OS"
	check "updates.conf aus der Antwortdatei (havora), übernommen" sut "grep -qx 'REBOOT=asap' /etc/bashclub/updates.conf && grep -qx 'UPDATE_CALENDAR=\"hourly\"' /etc/bashclub/updates.conf && systemctl cat bashclub-reboot.timer | grep -q 'OnCalendar=\\*:0/15' && systemctl is-active -q bashclub-updates-apply.service"
	check "keine eigene Neustart-Mechanik von havora" sut "! systemctl cat havora-reboot.timer >/dev/null 2>&1 && test ! -e /etc/apt/apt.conf.d/52havora-unattended-upgrades"
	# Die Pakete dürfen keinen Kernel ohne ZFS mitbringen (wireguard-tools
	# empfiehlt wireguard-modules; ZBM startete sonst den -rt-Kernel)
	check "Reboot-Guard: jeder Kernel mit ZFS" sut "bashclub-be check-reboot"
fi

echo "== S10: DC vom Client"
check "DNS SRV" infra "dig +short @$ip _ldap._tcp.ad.e2e.example.org SRV | grep -q 'dc.ad.e2e.example.org'"
# Erste Weiterleitung braucht Anlauf (DoT-Verbindung, DNSSEC-Anker von unbound)
check "DNS-Forwarder über unbound (≤ 30 s)" infra "for _ in 1 2 3 4 5 6; do dig +short @$ip debian.org | grep -q . && exit 0; sleep 5; done; exit 1"
check "LDAPS-Bind Administrator" sh -c "ssh $ssh_opts root@$ip 'tr -d \"\\n\" < /var/lib/havora/secrets/samba_admin' | ssh $ssh_opts debian@$infra 'umask 077; cat > /tmp/e2e-pw; LDAPTLS_REQCERT=never ldapwhoami -x -H ldaps://$ip -D administrator@ad.e2e.example.org -y /tmp/e2e-pw; rc=\$?; rm -f /tmp/e2e-pw; exit \$rc'"
check "SMB2 abgewiesen" infra "! smbclient -N -L //$ip -m SMB2 --option='client max protocol=SMB2_10' 2>&1 | grep -q Sharename"
check "Kerberos: kein Dollar-Ticket (implicit dollar = no)" sut "testparm -s --parameter-name='kdc name match implicit dollar without canonicalization' 2>/dev/null | grep -qx No"
check "Signiertes NTP (MS-SNTP)" infra "python3 /tmp/mssntp.py $ip 1000 1b | grep -q 'MAC gesetzt'"

if [ "$keep" = --stop-after-s10 ]; then
	echo "== Halt nach S10, VM $vmid bleibt ($failed Fehler)"
	exit 0
fi

echo "== S1: Neustart, Entsperren über Tang"
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
if [ "$base" = bashclub-os ]; then
	# Pakete seit dem Start: der Neustart war ein Probe-Boot
	check "Probe-Boot nach der Installation bestätigt" sut "grep -q 'Probe-Boot: rpool/ROOT/debian' /var/lib/bashclub-be/last-prepare && systemctl is-active -q bashclub-be-confirm.service && test \$(zpool get -H -o value bootfs rpool) = rpool/ROOT/debian"
fi
check "rpool/hv entsperrt" sut "test \$(zfs get -H -o value keystatus rpool/hv) = available"
check "DC healthy nach Neustart" wait_dc
check "Status nach Neustart grün" sut "! /usr/lib/check_mk_agent/local/havora | grep -E '^[23] '"
check "apply -n nach Neustart leer" sut "havora apply -n | grep -qx 'Keine Änderungen.'"

echo "== S1: Gegenprobe ohne Tang"
infra "sudo systemctl stop tangd.socket"
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
check "rpool/hv bleibt gesperrt" sut "test \$(zfs get -H -o value keystatus rpool/hv) = unavailable"
check "Kein Dienst-Manager von hv-identity" sut "! systemctl is-active -q user@\$(id -u hv-identity).service"
check "Status meldet gesperrte Daten" sut "/usr/lib/check_mk_agent/local/havora | grep -q '^2 \"Havora Daten\"'"
infra "sudo systemctl start tangd.socket"
check "Nach Tang-Start entsperrt (≤ 60 s)" sut "timeout 60 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "DC healthy nach Wiederanlauf" wait_dc 300

if [ "$keep" != --keep ]; then
	qm stop "$vmid" >/dev/null 2>&1; qm destroy "$vmid" --purge >/dev/null
	echo "== VM $vmid gelöscht"
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
