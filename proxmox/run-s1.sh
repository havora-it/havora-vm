#!/bin/sh
# ssh_opts wird bewusst aufgeteilt, Befehle für die Gegenseite bewusst
# lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Szenario S1 (Teile) und S10 (Teile) auf dem Proxmox der Sandbox, als root
# auf dem Proxmox-Host. Neue VM aus der Vorlage, Pakete und Antwortdatei aus
# <eingabe>, Prüfungen, danach VM löschen (--keep: behalten).
#
# Aufruf: run-s1.sh <eingabe-verzeichnis> [--keep | --stop-after-s10]
# <eingabe>: *.deb, havora.yaml, secrets.yaml, sut-prepare.sh, mssntp.py,
#   crowdsec-checks.sh, aus freehold-crowdsec: upstream/apt-source.sh als
#   crowdsec-apt-source.sh und share/keyrings/havora-thirdparty.asc
#   (BASE=bashclub-os: zusätzlich bashclub-os-sut.sh)
# BASE=bashclub-os: Testserver aus der bashclub-OS-ISO statt aus der Vorlage
# (Root auf ZFS, rpool vom Installer, OS-Updates über bashclub-updates)
# VMID, IP, MAC: andere Test-VM, z. B. wenn parallel ein zweiter Lauf läuft
# ALT=<verzeichnis mit *.deb>: Umstieg prüfen. Erst den alten Stand
# installieren, anwenden und einen AD-Nutzer anlegen, dann auf <eingabe>
# aktualisieren; der DC muss mit denselben Daten weiterlaufen.
# CROWDSEC_APT_URI: Kanal des Spiegels (Vorgabe stable; Pipeline: testing)
# CROWDSEC_UPGRADE_FROM=previous: erst die Vorversion von crowdsec und dem
#   Bouncer aus dem Spiegel, nach den CrowdSec-Prüfungen Update per
#   unattended-upgrades und dieselben Prüfungen noch einmal
set -u
input=$1
keep=${2:-}
template=${TEMPLATE:-9201}
vmid=${VMID:-9210}
ip=${IP:-10.91.0.110}
mac=${MAC:-52:54:00:91:01:10}
infra=10.91.0.20
alt=${ALT:-}
# UMSTIEG=reihe: alter Stand hat schon havora-identity-samba, nur die
# Samba-Reihe wechselt (SAMBA_ALT -> SAMBA_LINE, z. B. 4.24 -> 4.25)
umstieg=${UMSTIEG:-namen}
samba_line=${SAMBA_LINE:-4.24}
samba_alt=${SAMBA_ALT:-4.24}
alt_unit=samba-dc.service
[ "$umstieg" = reihe ] && alt_unit=havora-identity-samba.service
failed=0
apt_uri=${CROWDSEC_APT_URI:-}
upgrade_from=${CROWDSEC_UPGRADE_FROM:-}
# Je Test-VM eigene Dateien, falls ein zweiter Lauf parallel läuft
out=/tmp/e2e-$vmid
: >"$out-messung.txt"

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
# Bis bashclub-be confirm fertig ist (active = bestätigt bzw. nichts zu tun,
# failed = Rückfall). SSH ist vor multi-user.target erreichbar, die
# Bestätigung läuft erst danach und wartet bis zu 300 s auf ihre Prüfungen
wait_confirm() { sut "timeout 400 sh -c 'until s=\$(systemctl show -P ActiveState bashclub-be-confirm.service); [ \"\$s\" = active ] || [ \"\$s\" = failed ]; do sleep 3; done'"; }
# Bestätigter Probe-Boot: rpool/ROOT/debian läuft und ist bootfs, kein Rückfall
probe_confirmed() { wait_confirm && sut "grep -q 'Probe-Boot: rpool/ROOT/debian' /var/lib/bashclub-be/last-prepare && systemctl is-active -q bashclub-be-confirm.service && test \$(findmnt -no SOURCE /) = rpool/ROOT/debian && test \$(zpool get -H -o value bootfs rpool) = rpool/ROOT/debian && test ! -s /var/lib/bashclub-be/probe-failed"; }
# Tang für den Testserver stumm schalten (Pakete verwerfen, auch über den
# nächsten Neustart: wie ein ausgefallener Tang hinter WireGuard; ein
# gestoppter tangd wiese sofort ab) bzw. wieder freigeben. Nur auf dem
# Testserver, parallele Läufe nutzen denselben Tang
tang_silent() {
	sut "cat >/etc/e2e-tang-silent.nft" <<N
table inet e2e_tang {
	chain out {
		type filter hook output priority -50; policy accept;
		ip daddr $infra tcp dport 80 drop
	}
}
N
	sut "cat >/etc/systemd/system/e2e-tang-silent.service" <<'U'
[Unit]
Description=E2E: Tang stumm (Pakete verwerfen)
DefaultDependencies=no
Before=havora-unlock.service network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/e2e-tang-silent.nft
[Install]
WantedBy=sysinit.target
U
	sut "systemctl daemon-reload && systemctl enable -q e2e-tang-silent.service"
}
tang_back() { sut "systemctl disable -q e2e-tang-silent.service; nft delete table inet e2e_tang; rm -f /etc/systemd/system/e2e-tang-silent.service /etc/e2e-tang-silent.nft; systemctl daemon-reload"; }
# wait_dc [sekunden] [unit]: bis der DC aktiv ist (Notify=healthy: erst gesund)
wait_dc() { sut "timeout ${1:-240} sh -c 'until systemctl --user -M hv-identity@ is-active -q ${2:-havora-identity-samba.service}; do sleep 5; done'"; }
# Namen aller Container von hv-identity, sortiert, durch Leerzeichen getrennt
# shellcheck disable=SC2016 # $(id …) wertet erst der Testserver aus
identity_containers() { sut 'runuser -u hv-identity -- env XDG_RUNTIME_DIR=/run/user/$(id -u hv-identity) podman ps -a --format "{{.Names}}" | sort | xargs'; }
# Genau ein Container: der DC unter dem Namen nach dem Schema (die
# Provisionierung läuft mit --rm und verschwindet)
only_new_dc() { [ "$(identity_containers)" = havora-identity-samba ]; }
# Update-Pfad (ALT=): Dienste überstehen das Paket-Update ohne apply
# (freehold-core#190). Prüfskript aus <eingabe> oder neben diesem Skript
upd_script="$input/update-checks.sh"
[ -e "$upd_script" ] || upd_script="$(dirname "$0")/s1/update-checks.sh"
upd() { timeout 900 ssh $ssh_opts "root@$ip" "sh -s $1" <"$upd_script"; }
# Prüfung von havora-crowdsec; Zeilen mit MESSUNG zeigen Messwerte
cs() {
	sut "sh /root/crowdsec-checks.sh $*" >"$out-cs.txt" 2>&1
	rc=$?
	grep '^MESSUNG ' "$out-cs.txt" | sed 's/^MESSUNG //' >>"$out-messung.txt"
	grep -v '^MESSUNG ' "$out-cs.txt"
	return $rc
}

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
	qm clone "$template" "$vmid" --name havora-e2e-s1 ${STORAGE:+--full --storage "$STORAGE"} >/dev/null || { echo "Klonen gescheitert"; exit 1; }
	qm set "$vmid" --ipconfig0 "ip=$ip/24,gw=10.91.0.1" --memory 6144 --cores 4 \
		--scsi1 local-lvm:20,discard=on >/dev/null || exit 1
	qm start "$vmid" || exit 1
fi
wait_sut || { echo "Testserver nicht erreichbar"; exit 1; }

thp=$(infra "sudo tang-show-keys" | head -1)
scp $ssh_opts -q "$input/mssntp.py" "debian@$infra:/tmp/mssntp.py"
disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
scp $ssh_opts -q "$input"/*.deb "$input/havora.yaml" "$input/secrets.yaml" "$input/sut-prepare.sh" \
	"$input/crowdsec-checks.sh" "$input/crowdsec-apt-source.sh" "$input/havora-thirdparty.asc" "root@$ip:/root/"
check "Installer-Ersatz (Pool, Tang, Test-Registry)" sut "CROWDSEC_APT_URI='$apt_uri' sh /root/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
# DNS-Mitschnitt ab hier: Central API darf nie gefragt werden
sut "sh /root/crowdsec-checks.sh mitschnitt-start"
pinned=""
if [ "$upgrade_from" = previous ]; then
	pinned=$(sut "sh /root/crowdsec-checks.sh vorversionen")
	echo "       Vorversionen: $pinned"
fi
sut "sed -i 's/__TANG_THP__/$thp/' /root/havora.yaml && install -m 0600 /root/havora.yaml /root/secrets.yaml /var/lib/havora/"
if [ -n "$alt" ]; then
	echo "== Umstieg: alter Stand aus $alt"
	sut "mkdir -p /root/alt"
	scp $ssh_opts -q "$alt"/*.deb "root@$ip:/root/alt/"
	# $pinned schon hier: crowdsec kommt mit dem alten Stand zuerst auf den Server
	check "Alter Stand: Pakete installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/alt/*.deb $pinned"
	check "Alter Stand: havora apply" sut "havora apply"
	check "Alter Stand: DC healthy ($alt_unit)" wait_dc 300 $alt_unit
	check "Alter Stand: AD-Nutzer e2e-umstieg anlegen" sut "samba-tool user add e2e-umstieg --random-password >/dev/null && samba-tool user show e2e-umstieg --attributes=objectGUID | grep '^objectGUID:' >/root/e2e-umstieg.guid && test -s /root/e2e-umstieg.guid"
	[ "$failed" -eq 0 ] || { echo "== Abbruch: alter Stand gescheitert ($failed Fehler)"; exit 1; }
	check "Alter Stand: aktive Units gemerkt" upd vorher
fi
check "Pakete installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/*.deb $pinned"
if [ -n "$alt" ]; then
	check "Update ohne apply: vorher aktive Units laufen, nichts failed, Container-DNS antwortet, Container healthy" upd nachher
fi
# Ohne Grundlage sind alle weiteren Prüfungen wertlos
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }
# Anderer Kanal des Spiegels auch in der Antwortdatei, sonst stellte apply
# die Quelle auf stable zurück. Erst nach dem alten Stand, dessen Schema
# crowdsec.apt nicht kennen muss
if [ -n "$apt_uri" ]; then
	sut "sed -i 's|^crowdsec:\$|crowdsec:\\n  apt: {uri: \"$apt_uri\"}|' /var/lib/havora/havora.yaml"
fi
if [ -n "$alt" ]; then
	check "Umstieg: vor apply läuft der alte DC, Wrapper findet ihn" sut "systemctl --user -M hv-identity@ is-active -q $alt_unit && samba-tool user show e2e-umstieg >/dev/null"
	if [ "$umstieg" = reihe ]; then
	check "Umstieg: vor apply noch Samba $samba_alt" sut "samba-tool --version | grep -q '^$samba_alt\\.'"
	else
	check "Umstieg: apply -n zeigt den Wechsel" sut "havora apply -n >/tmp/umstieg.txt; grep -q 'samba-dc.container: entfernen' /tmp/umstieg.txt && grep -q 'havora-identity-samba.container: neu' /tmp/umstieg.txt"
	fi
fi
# Testliste für crowdsec.blocklists (e2e): importiert werden nur 203.0.113.7
# und 198.51.100.0/24; reservierte Netze, WireGuard-Peer, internes Netz und
# crowdsec.allowlist verwirft der Importer
sut "printf '%s\\n' '# E2E-Testliste' 203.0.113.7 198.51.100.0/24 10.0.0.0/8 127.0.0.1 10.77.0.10 10.91.0.20 192.0.2.200 > /var/lib/havora/e2e-blocklist.txt"

echo "== S1: Installation aus Antwortdatei"
check "havora validate" sut "havora validate"
check "havora apply (Exit-Code 0)" sut "havora apply"
check "Idempotenz: apply -n leer" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
# Havora Backup: Testserver ohne Replikation, CRIT (Entscheidung 7d)
check "Status: nichts WARN/CRIT (außer Backup)" sut "! /usr/lib/check_mk_agent/local/havora | grep -v '\"Havora Backup\"' | grep -E '^[123] '"
check "Namensschema: einziger Container von hv-identity ist havora-identity-samba" only_new_dc
# Spalten: DIENST KOMPONENTE NUTZER ZUSTAND HEALTH IMAGE VERSION PORTS
check "havora status: identity samba active/running healthy havora-identity/samba" sut "havora status >/tmp/status.txt && awk '\$1 == \"identity\" && \$2 == \"samba\" && \$4 == \"active/running\" && \$5 == \"healthy\" && \$6 == \"registry.havora-it.de/havora-identity/samba:$samba_line\"' /tmp/status.txt | grep -q ."
sut "cat /tmp/status.txt" >"$out-status.txt" 2>&1
check "havora logs identity-samba: Container und Dienste-Manager" sut "havora logs identity-samba -n 500 >/tmp/logs.txt && grep -q 'havora-identity-samba.service' /tmp/logs.txt && grep -v ' systemd\[' /tmp/logs.txt | grep -q ."
check "samba-tool (Wrapper) domain info" sut "samba-tool domain info 127.0.0.1 | grep -qi 'ad.e2e.example.org'"
if [ -n "$alt" ]; then
	[ "$umstieg" = reihe ] && check "Umstieg: DC läuft mit Samba $samba_line" sut "samba-tool --version | grep -q '^$samba_line\\.' && samba-tool dbcheck --cross-ncs >/tmp/dbcheck.txt 2>&1"
	[ "$umstieg" = reihe ] || check "Umstieg: alte Quadlets und Units weg (samba-dc, samba-provision)" sut "! ls /etc/containers/systemd/users/\$(id -u hv-identity)/ | grep -v '^havora-identity-samba' && ! systemctl --user -M hv-identity@ cat samba-dc.service >/dev/null 2>&1"
	check "Umstieg: AD-Nutzer e2e-umstieg mit derselben objectGUID" sut "samba-tool user show e2e-umstieg --attributes=objectGUID | grep '^objectGUID:' | cmp - /root/e2e-umstieg.guid"
fi

if [ "$base" = bashclub-os ]; then
	echo "== S1: OS-Updates über bashclub OS"
	check "updates.conf aus der Antwortdatei (havora), übernommen" sut "grep -qx 'REBOOT=asap' /etc/bashclub/updates.conf && grep -qx 'UPDATE_CALENDAR=\"hourly\"' /etc/bashclub/updates.conf && systemctl cat bashclub-reboot.timer | grep -q 'OnCalendar=\\*:0/15' && systemctl is-active -q bashclub-updates-apply.service"
	check "keine eigene Neustart-Mechanik von havora" sut "! systemctl cat havora-reboot.timer >/dev/null 2>&1 && test ! -e /etc/apt/apt.conf.d/52havora-unattended-upgrades"
	# Die Pakete dürfen keinen Kernel ohne ZFS mitbringen (wireguard-tools
	# empfiehlt wireguard-modules; ZBM startete sonst den -rt-Kernel)
	check "Reboot-Guard: jeder Kernel mit ZFS" sut "bashclub-be check-reboot"
fi

if [ "$upgrade_from" = previous ]; then
	# Vor den übrigen Prüfungen: Die Vorversion ist nur Ausgangspunkt, alle
	# weiteren Prüfungen laufen mit der neuen Version (cscli 1.8.1 filtert
	# "decisions list/delete -i" anders und trifft ganze Import-Alerts)
	echo "== S1: CrowdSec-Update über den Spiegel"
	check "Vor dem Update: Dienste aktiv, Spamhaus importiert" sh -c "ssh $ssh_opts root@$ip 'sh /root/crowdsec-checks.sh dienste && sh /root/crowdsec-checks.sh spamhaus && sh /root/crowdsec-checks.sh vor-update'"
	check "Status meldet bereitstehendes Update" cs update-gemeldet
	check "unattended-upgrades installiert das Update aus dem Spiegel" cs update
	check "Nach dem Update: Engine und Bouncer laufen, Decisions und nft-Sets wie vorher" cs nach-update
	check "Nach dem Update: genau ein Bouncer, Abruf < 2 min" cs bouncer
	check "Nach dem Update: keine Erfassung aus cscli setup, apply -n leer" sut "! ls /etc/crowdsec/acquis.d/setup.*.yaml 2>/dev/null && havora apply -n | grep -qx 'Keine Änderungen.'"
fi

echo "== S1: CrowdSec (havora-crowdsec, ADR 0023)"
check "CrowdSec: Engine, Bouncer, sync und Import-Timer aktiv" cs dienste
check "CrowdSec: LAPI und Metriken nur auf 127.0.0.1" cs lapi-lokal
check "CrowdSec: LAPI von außen nicht erreichbar" infra "! timeout 5 bash -c '</dev/tcp/$ip/8180'"
check "CrowdSec: CAPI aus" cs capi-aus
check "CrowdSec: Tabellen ip crowdsec, ip6 crowdsec6 neben inet host" cs tabellen
check "CrowdSec: genau ein Bouncer, Abruf < 2 min" cs bouncer
check "CrowdSec: Spamhaus DROP v4/v6 importiert, im nft-Set" cs spamhaus
check "CrowdSec: erneuter Import ohne doppelte Decisions" cs doppelte
check "CrowdSec: Testliste ohne reservierte Netze und Allowlist" cs e2e-liste
check "CrowdSec: Allowlist weist Decisions ab (WireGuard, intern, crowdsec.allowlist)" cs allowlist
check "CrowdSec: reload havora-firewall lässt die Sets stehen" cs firewall-reload
check "CrowdSec: Fehlanmeldungen aus internem Netz sperren nicht" sh -c "
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do ssh $ssh_opts debian@$infra \"ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 e2e-intern\$i@$ip true\" 2>/dev/null; done
	sleep 5; ssh $ssh_opts root@$ip 'sh /root/crowdsec-checks.sh nicht-gesperrt 10.91.0.20'"
cs angreifer >/dev/null 2>&1 || echo "       (Angreifer-Namespace: Aufbau gescheitert)"
cs bruteforce 192.0.2.7 >/dev/null 2>&1
check "CrowdSec: SSH-Bruteforce (192.0.2.7) wird gesperrt, nft verwirft" cs gesperrt 192.0.2.7
cs bruteforce 192.0.2.200 >/dev/null 2>&1
check "CrowdSec: SSH-Bruteforce aus crowdsec.allowlist (192.0.2.200) nicht gesperrt" cs nicht-gesperrt 192.0.2.200 ping
check "CrowdSec: Testaufbau entfernt, inet host wiederhergestellt" cs angreifer-weg
check "CrowdSec: Status grün mit Namensnennung" cs status
check "CrowdSec: Paketquelle ist der Spiegel (apt policy)" cs spiegel
check "CrowdSec: keine Verbindung zur Central API (DNS-Mitschnitt)" cs mitschnitt
check "Idempotenz nach CrowdSec-Prüfungen: apply -n leer" sut "havora apply -n | grep -qx 'Keine Änderungen.'"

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
	check "Probe-Boot nach der Installation bestätigt" probe_confirmed
fi
check "rpool/hv entsperrt" sut "test \$(zfs get -H -o value keystatus rpool/hv) = available"
check "DC healthy nach Neustart" wait_dc
check "Status nach Neustart grün" sut "! /usr/lib/check_mk_agent/local/havora | grep -E '^[23] '"
check "apply -n nach Neustart leer" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
check "CrowdSec nach Neustart: aktiv, Decisions erhalten" cs neustart

echo "== S1: Gegenprobe ohne Tang (stumm)"
tang_silent
# bashclub OS: Änderung seit dem Start, der Neustart ist ein Probe-Boot. Das
# Entsperren darf multi-user.target nicht bis über das Probe-Fenster
# (Watchdog ab 120 s) aufhalten, sonst fiele das System zurück
if [ "$base" = bashclub-os ]; then sut "bashclub-be snapshot e2e-gegenprobe" >/dev/null; fi
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
if [ "$base" = bashclub-os ]; then
	check "Probe-Boot trotz stummem Tang bestätigt (Watchdog, kein Rückfall)" probe_confirmed
fi
check "rpool/hv bleibt gesperrt" sut "test \$(zfs get -H -o value keystatus rpool/hv) = unavailable"
check "Kein Dienst-Manager von hv-identity" sut "! systemctl is-active -q user@\$(id -u hv-identity).service"
check "Status meldet gesperrte Daten" sut "/usr/lib/check_mk_agent/local/havora | grep -q '^2 \"Havora Daten\"'"
check "CrowdSec läuft nicht ohne Daten" cs gesperrte-daten
tang_back
check "Nach Tang-Start entsperrt (≤ 60 s)" sut "timeout 60 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "DC healthy nach Wiederanlauf" wait_dc 300
check "CrowdSec nach dem Entsperren gestartet" sut "timeout 120 sh -c 'until sh /root/crowdsec-checks.sh dienste; do sleep 5; done'"

if [ "$keep" != --keep ]; then
	qm stop "$vmid" >/dev/null 2>&1; qm destroy "$vmid" --purge >/dev/null
	echo "== VM $vmid gelöscht"
fi
if [ -s "$out-messung.txt" ]; then
	echo "== Messwerte"
	sed 's/^/       /' "$out-messung.txt"
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
