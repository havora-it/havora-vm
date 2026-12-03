#!/bin/sh
# Befehle für die Gegenseite werden bewusst lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Volllauf (auf pvebuild als root, unter der VM-Sperre; Start: start.sh):
# alle Basismodule plus cloud, dms und meet aus havora-testing, wie ein
# Kundenserver sie bekäme. Images aus der Test-Registry. Basis: Gesamt-E2E
# freehold-vm/proxmox/run-full.sh (Testnetz, Prüfskripte).
#
# MODE=upgrade: erst die Paketlinie vom 10.11. früh (havora-core 0.109.0 …,
#   gepinnt) installieren und anwenden, dann auf den neuesten Stand von
#   havora-testing heben; apply-auto (Timer, updates.apply: immediate) muss
#   von selbst laufen, danach apply, Prüfungen, Anwenden über havora-admin,
#   Neustart.
# MODE=fresh: gleich den neuesten Stand installieren, sonst gleiche Prüfungen.
#
# Aufruf: volllauf-e2e.sh <eingabe>   (VMID, IP, MAC, PORT, MODE aus der Umgebung)
set -u
input=$(cd "$1" && pwd)
vmid=${VMID:?}
ip=${IP:?}
mac=${MAC:?}
mode=${MODE:-upgrade}
infra=10.91.0.20
domain=e2e.example.org
havora_apt=http://192.168.221.6:8080/pulp/content/havora/testing
apt_proxy=http://10.91.0.20:3142
packages="havora-host havora-firewall havora-crowdsec havora-identity havora-proxy havora-valkey havora-db havora-mariadb havora-antivirus havora-archive havora-mail havora-vault havora-chat havora-turn havora-pki havora-admin havora-cloud havora-dms havora-meet havora-files"
# Stand havora-core 0.109.0 auf main (2026-11-10 03:23), je Repo die Version auf main zu dieser Zeit
old="havora-core=0.109.0 havora-host=0.109.0 havora-firewall=0.3.0 havora-crowdsec=0.3.1 havora-proxy=0.22.0 havora-identity=0.44.0 havora-valkey=0.2.1 havora-db=0.5.0 havora-postgres=0.5.0 havora-mariadb=0.3.0 havora-antivirus=0.3.1 havora-archive=0.6.0 havora-mail=0.34.1 havora-vault=0.8.0 havora-chat=0.7.0 havora-turn=0.1.2 havora-pki=0.6.0 havora-admin=0.11.0 havora-cloud=0.7.0 havora-dms=0.6.0 havora-meet=0.2.0 havora-files=0.5.0"
failed=0
out=/tmp/e2e-volllauf-$vmid
: >"$out-messung.txt"
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=60"
sut() { timeout 900 ssh $ssh_opts "root@$ip" "cd /; $*"; }
sut_long() { timeout 3600 ssh $ssh_opts "root@$ip" "cd /; $*"; }
infra() { timeout 300 ssh $ssh_opts "debian@$infra" "$@"; }
check() {
	name=$1
	shift
	if "$@" >"$out-check.txt" 2>&1; then
		echo "OK     $name"
		grep -E '^(OK|BEFUND) ' "$out-check.txt" | sed -E 's/^(OK|BEFUND) /       /'
	else
		echo "FEHLER $name"
		sed 's/^/       /' "$out-check.txt" | tail -25
		failed=$((failed + 1))
	fi
	grep '^MESSUNG ' "$out-check.txt" | sed 's/^MESSUNG //' >>"$out-messung.txt"
}
# Wie check, zählt aber nicht als Fehler (alte Paketlinie, Beobachtungen)
befund() {
	name=$1
	shift
	if "$@" >"$out-check.txt" 2>&1; then
		echo "BEFUND $name: erfüllt"
	else
		echo "BEFUND $name: NICHT erfüllt"
		sed 's/^/       /' "$out-check.txt" | tail -25
	fi
}
wait_sut() {
	sleep 15
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
mc() { sut "E2E_DOMAIN=$domain bash /root/e2e/checks.sh $*"; }
pc() { sut "E2E_DOMAIN=$domain bash /root/e2e/proxy-checks.sh $*"; }
fc() { sut "bash /root/e2e/full-checks.sh $*"; }
ex() { sut "E2E_DOMAIN=$domain bash /root/e2e/exposure-e2e.sh $*"; }
id_e2e() { sut "python3 /root/identity-e2e.py $*"; }
fe() { sut "FILES_ADDR=10.91.0.182 bash /root/e2e/files-e2e.sh $*"; }
mail_loc() { sut "MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py $*"; }
now() { sut "date +%s"; }
idempotent() { sut "havora apply -n >/tmp/apply-n.txt 2>&1; grep -qx 'Keine Änderungen.' /tmp/apply-n.txt || { grep -v '^    ' /tmp/apply-n.txt | head -30; false; }"; }
apply_full() {
	sut_long "havora apply >/root/apply-$1.txt 2>&1; rc=\$?; grep -v '^  ' /root/apply-$1.txt | tail -12; test \$rc = 0"
}
status_ok() { fc status "'Havora Wiederherstellung'" "$@"; }
# Status mit Wiederholung (Abgleiche laufen nach dem Start an), höchstens 6 min
status_wait() {
	for _ in $(seq 18); do
		ssh $ssh_opts "root@$ip" "bash /root/e2e/full-checks.sh status 'Havora Wiederherstellung'" >/dev/null 2>&1 && break
		sleep 20
	done
	status_ok
}
# Alle Prozesse/Units von identity aktiv (Fehlerbild 10.11.: identity nach abgebrochenem apply aus)
identity_up() {
	sut "systemctl --user -M hv-identity@ is-active havora-identity-samba.service havora-identity-authelia.service havora-identity-samadcon.service"
}
firewall_ok() {
	sut "nft -c -f /usr/share/havora-firewall/host.nft && echo 'OK host.nft prüft (nft -c)'; nft list table inet host >/tmp/nft-host.txt && echo \"OK Tabelle inet host geladen (\$(grep -c 'dport' /tmp/nft-host.txt) Port-Regeln)\"; grep -q 'policy drop' /tmp/nft-host.txt; for f in /etc/havora/firewall.d/*.nft; do nft -c -f \$f >/dev/null 2>&1 || echo \"Hinweis: \$f einzeln nicht prüfbar\"; done; systemctl is-active -q havora-firewall.service 2>/dev/null || systemctl is-active -q nftables.service"
}
versions_latest() {
	sut "rc=0; for p in havora-core $packages; do v=\$(dpkg-query -W -f '\${Version}' \$p 2>/dev/null) || { echo \"\$p fehlt\"; rc=1; continue; }; c=\$(LC_ALL=C apt-cache policy \$p | awk '/Candidate:/ {print \$2}'); [ \"\$v\" = \"\$c\" ] && echo \"OK \$p \$v\" || { echo \"\$p \$v, Kandidat \$c\"; rc=1; }; done; exit \$rc"
}
cleanup() {
	qm stop "$vmid" >/dev/null 2>&1
	qm destroy "$vmid" --purge >/dev/null 2>&1 && echo "== VM $vmid gelöscht"
}
# Nach dem Neustart: Namespaces, Test-SMTP, Soll-Records in Knot (Testaufbau)
testnetz_neu() {
	mc netze >/dev/null 2>&1
	mc smtp >/dev/null 2>&1
	mail_loc dns-publish "$domain" >/dev/null 2>&1
	sut "havora-mail dns --check >/dev/null 2>&1"
}
reboot_healthy() {
	start=$1
	for _ in $(seq 180); do
		if fc healthy-all >"$out-healthy.txt" 2>&1; then
			tail -1 "$out-healthy.txt"
			echo "MESSUNG Neustart bis alle Container healthy: $(($(date +%s) - start)) s"
			return 0
		fi
		sleep 5
	done
	cat "$out-healthy.txt"
	return 1
}
# Test-CA (Pebble) im Host; Dienste lesen sie beim Start
# Danach certsync-refresh einmal selbst anstoßen und auf Stalwart warten: Der Lauf
# setzt den Timer (OnUnitActiveSec=15min) zurück, so fällt kein Neustart von
# Stalwart wegen der neuen ca-bundle in die Mail-Prüfungen (Volllauf 2026-12-03)
ca_restart() {
	sut "cp /root/e2e-acme-root.pem /usr/local/share/ca-certificates/e2e-acme.crt && update-ca-certificates >/dev/null && systemctl --user -M hv-identity@ restart havora-identity-authelia.service && systemctl --user -M hv-vault@ restart havora-vault-vaultwarden.service && systemctl --user -M hv-chat@ restart havora-chat-mas.service havora-chat-lk-jwt.service && systemctl --user -M hv-cloud@ restart havora-cloud-collabora.service havora-cloud-opencloud.service && systemctl --user -M hv-dms@ restart havora-dms-paperless.service && systemctl --user -M hv-meet@ restart havora-meet-api.service && havora-mail certsync && systemctl --user -M hv-mail@ restart havora-mail-bulwark.service && systemctl start havora-turn-certsync-refresh.service && test ! -e /srv/hv/mail/tls/placeholder && systemctl start havora-mail-certsync-refresh.service && for _ in \$(seq 36); do systemctl --user -M hv-mail@ is-active -q havora-mail-stalwart.service && break; sleep 5; done && systemctl --user -M hv-mail@ is-active -q havora-mail-stalwart.service"
}
# Container-DNS (havora-core >= 0.135.0) und Busfehler-Wackler (havora-core 0.136.1)
container_dns() { sut "sh /root/e2e/volllauf-checks.sh container-dns"; }
bus_wobble() { sut "sh /root/e2e/volllauf-checks.sh bus-wobble"; }
# Neu seit 2026-11-16 (Beta-Vorprüfung 2026-11-25)
vc() { sut "E2E_DOMAIN=$domain sh /root/e2e/volllauf-checks.sh $*"; }
dump_diag() {
	sut "havora status 2>&1 | grep -E 'WARN|CRIT|UNKNOWN' | cut -c1-220 | head -30; journalctl -p err --since -30min --no-pager -q | tail -15" 2>&1 | sed 's/^/       diag: /'
}

echo "== VM $vmid ($ip), MODE=$mode, bashclub OS aus der ISO (16 GB RAM, Platte ${DISK:-32} GB)"
MEMORY=16384 DISK=${DISK:-32} PORT=${PORT:?} sh "$input/bashclub-os-sut.sh" "$vmid" "$ip" "$mac" || { echo "FEHLER Installation gescheitert"; cleanup; exit 1; }
wait_sut || { echo "FEHLER Testserver nicht erreichbar"; cleanup; exit 1; }

thp=$(infra "sudo tang-show-keys" | head -1)
disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
sut "mkdir -p /root/e2e"
scp $ssh_opts -q -r "$input"/* "root@$ip:/root/e2e/"
sut "cd /root/e2e && cp crowdsec-apt-source.sh havora-thirdparty.asc identity-e2e.py smtp-sink.py vault-e2e.py send-e2e.py smtp-e2e.py mail-e2e.py cloud-e2e.py chat-e2e.py /root/"
check "Installer-Ersatz (rpool/hv, Tang, Test-Registry)" sut "sh /root/e2e/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
check "Paketquellen: havora-testing, apt.bashclub.org testing" sut "APT_PROXY=$apt_proxy sh /root/e2e/quelle.sh $havora_apt"
check "Testnetz: Pebble, Knot, Namespaces extern und lan" mc testnetz
check "Testnetz: DNSSEC für $domain (Knot)" sut "E2E_DOMAIN=$domain bash /root/e2e/e2e-extra.sh testnetz2"
sut "sed 's/__TANG_THP__/$thp/' /root/e2e/havora.yaml >/root/havora.yaml"
check "Antwortdatei mit Wurzel der ACME-CA" mc antwortdatei
sut "dpkg-query -W 'bashclub-*' 'linux-image-*' 2>/dev/null" | sed 's/^/       Stand OS: /'
inst="export DEBIAN_FRONTEND=noninteractive; i() { apt-get -o DPkg::Lock::Timeout=600 install -qq -y \"\$@\" || { echo 'zweiter Versuch ohne apt-Cache'; apt-get -o DPkg::Lock::Timeout=600 -o Acquire::http::No-Cache=true install -qq -y \"\$@\"; }; }"
if [ "$mode" = upgrade ]; then
	# Pin auf die alte Linie, damit unattended-upgrades nicht vorgreift
	pins=$(for x in $old; do printf 'Package: %s\\nPin: version %s\\nPin-Priority: 1001\\n\\n' "${x%=*}" "${x#*=}"; done)
	sut "printf '$pins' >/etc/apt/preferences.d/99-e2e-alte-linie"
	check "ALT: Pakete der Linie 0.109 aus havora-testing (gepinnt)" sut_long "$inst; i $old"
	check "ALT: installierte Versionen wie gepinnt" sut "rc=0; for x in $old; do v=\$(dpkg-query -W -f '\${Version}' \${x%=*}); [ \"\$v\" = \${x#*=} ] || { echo \"\$x: \$v\"; rc=1; }; done; exit \$rc"
else
	check "Pakete (neuester Stand) aus havora-testing" sut_long "$inst; i $packages"
	if ls "$input"/debs/*.deb >/dev/null 2>&1; then
		check "BRANCH-STAND (nicht aus havora-testing): $(ls "$input"/debs | tr '\n' ' ')" sut_long "export DEBIAN_FRONTEND=noninteractive; apt-get -o DPkg::Lock::Timeout=600 install -qq -y /root/e2e/debs/*.deb"
	fi
fi
sut "dpkg-query -W 'havora-*'" | tr '\n' ' ' | sed 's/^/       Stand: /;s/$/\n/'
check "Werkzeuge für die DKIM-Prüfung (python3-dkim)" fc dkim-tools
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; cleanup; exit 1; }

phase() {
	p=$1
	check "$p: havora validate (ohne FEHLER)" sh -c "ssh $ssh_opts root@$ip 'havora validate' 2>&1 | tee /dev/stderr | grep -q '^OK'"
	ssh $ssh_opts "root@$ip" "havora validate" 2>&1 | grep -E '^(WARNUNG|HINWEIS|FEHLER)' | cut -c1-250 | sed "s/^/       $p validate: /"
	t0=$(date +%s)
	check "$p: havora apply" apply_full "$p"
	echo "MESSUNG $p: Dauer apply $(($(date +%s) - t0)) s" >>"$out-messung.txt"
	check "$p: apply -n leer (Idempotenz)" idempotent
	check "$p: alle Container healthy (≤ 15 min)" fc wait-healthy "$(now)" 900
	check "$p: identity vollständig aktiv" identity_up
	befund "$p: Neustart nach Updates nur im Wartungsfenster 2099 (kein Auto-Neustart im Lauf)" sut "sh /root/e2e/volllauf-checks.sh reboot-window"
}

if [ "$mode" = upgrade ]; then
	echo "== Alte Linie (havora-core 0.109.0): Einrichtung"
	befund "ALT: havora validate" sh -c "ssh $ssh_opts root@$ip 'havora validate' 2>&1 | grep -q '^OK'"
	check "ALT: havora apply" apply_full alt
	befund "ALT: apply -n leer" idempotent
	befund "ALT: alle Container healthy (≤ 15 min)" fc wait-healthy "$(now)" 900
	check "ALT: Zertifikat *.$domain von der ACME-CA" pc zertifikat
	befund "ALT: Test-CA im Host, Dienste neu gestartet" ca_restart
	befund "ALT: alle Container healthy nach Neustart der Dienste" fc wait-healthy "$(now)" 600
	mc smtp >/dev/null 2>&1
	befund "ALT: Status ohne WARN/CRIT" status_wait
	befund "ALT: apply -n leer (vor dem Upgrade)" idempotent
	# Ausgangsdaten, die das Upgrade überstehen müssen (Testhilfen von main, darum Befund)
	befund "ALT: AD-Nutzer e2e-anna, e2e-bert (identity-e2e)" id_e2e users
	befund "ALT: Mail anna → bert (587) und IMAP" sh -c "ssh $ssh_opts root@$ip 'cd /; MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py submission e2e-anna e2e-bert && MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py imap e2e-bert'"
	check "ALT: Ausgangsdaten (AD-Nutzer e2e-upgrade, Mail-Betreff, Freigabe, Datasets, Container)" vc data-before
	sut "havora apply-auto show 2>&1 | head -5" | sed 's/^/       ALT apply-auto: /'

	echo "== Upgrade auf den neuesten Stand von havora-testing"
	sut "rm -f /etc/apt/preferences.d/99-e2e-alte-linie"
	t0=$(date +%s)
	check "Upgrade: apt-get full-upgrade (wie unattended-upgrades)" sut_long "export DEBIAN_FRONTEND=noninteractive; apt-get -o DPkg::Lock::Timeout=600 update -qq && apt-get -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -qq -y full-upgrade >/root/upgrade.txt 2>&1; rc=\$?; grep -iE 'error|fehler|warn' /root/upgrade.txt | tail -10; test \$rc = 0"
	echo "MESSUNG Upgrade: Dauer apt $(($(date +%s) - t0)) s" >>"$out-messung.txt"
	if ls "$input"/debs/*.deb >/dev/null 2>&1; then
		check "BRANCH-STAND (nicht aus havora-testing): $(ls "$input"/debs | tr '\n' ' ')" sut_long "export DEBIAN_FRONTEND=noninteractive; apt-get -o DPkg::Lock::Timeout=600 install -qq -y /root/e2e/debs/*.deb"
	else
		check "Upgrade: alle Pakete auf dem Kandidaten von havora-testing" versions_latest
	fi
	sut "dpkg-query -W 'havora-*'" | tr '\n' ' ' | sed 's/^/       Stand: /;s/$/\n/'
	check "Upgrade: Snapshot von rpool/hv vor dem dpkg-Lauf (APT-Hook)" vc apt-snapshots "$((t0 - 60))"
	befund "Upgrade: Migration der Antwortdatei ausstehend (vor apply-auto)" vc migration-pending
	check "Upgrade: apply ausstehend markiert (APT-Hook)" sut "test -e /var/lib/havora-apply/pending && havora apply-auto show 2>&1 | head -5"
	# immediate: 300 s nach dem letzten dpkg-Lauf, Timer alle 5 min
	t0=$(date +%s)
	check "Upgrade: apply-auto läuft von selbst (Timer) und endet mit applied (≤ 30 min)" sut_long "python3 /root/e2e/volllauf-checks.py apply-auto-wait $t0 1800"
	echo "MESSUNG Upgrade: Warten auf apply-auto $(($(date +%s) - t0)) s" >>"$out-messung.txt"
	sut "h=\$(havora apply-auto history --json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"entries\"][0][\"id\"])'); havora apply-auto history --id \$h | grep -E 'FEHLER|WARNUNG|abgebrochen|übersprungen|Error' | head -20" | sed 's/^/       apply-auto: /'
	befund "Upgrade: Antwortdatei ohne fehlende Angaben" sut "havora answers missing"
	# Bis havora-core 0.127.2 meldet die Historie einen laufenden apply-auto als abgebrochen: auf die Sperre warten
	sut_long "timeout 3000 flock /run/havora/apply.lock true"
	phase NEU
	check "NEU: Zertifikat noch gültig, certsync" sh -c "ssh $ssh_opts root@$ip 'havora-mail certsync >/dev/null 2>&1; systemctl start havora-turn-certsync-refresh.service 2>/dev/null; true'"
	check "Upgrade: Antwortdatei migriert (modul-stufen), validate ohne veraltet" vc migration-done
	check "Upgrade: Daten erhalten (AD-Nutzer, Freigabe, Datasets)" vc data-after
	check "Upgrade: Mail von vor dem Upgrade per IMAP da" sut "s=\$(cat /root/e2e-upgrade/mail-subject); test -n \"\$s\" && MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py imap e2e-bert \"\$s\""
	check "TURN: coturn liefert das Wildcard (kein Platzhalter)" vc turn-cert
else
	echo "== Einrichtung (neuester Stand)"
	phase NEU
	check "Zertifikat *.$domain von der ACME-CA" pc zertifikat
	# vor ca_restart (startet certsync-refresh selbst): Fix turn#10
	check "TURN: coturn liefert nach dem ersten Start das Wildcard (kein Platzhalter)" vc turn-cert
	check "Test-CA im Host, Dienste neu gestartet" ca_restart
	check "Alle Container healthy nach Neustart der Dienste" fc wait-healthy "$(now)" 600
	mc smtp >/dev/null 2>&1
fi
check "Mail: Soll-Records per RFC 2136 in Knot (Testaufbau)" mail_loc dns-publish "$domain"
sut "havora-mail dns --check >/dev/null 2>&1; havora-chat sync >/dev/null 2>&1; systemctl start havora-mail-addressbook.service havora-mail-blocklists.service >/dev/null 2>&1"

echo "== Prüfungen auf dem neuesten Stand"
check "Firewall-Satz lädt (nft -c, Tabelle inet host, policy drop)" firewall_ok
check "exposure list --live ohne Abweichung, Status Erreichbarkeit OK" ex live
check "Status ohne WARN/CRIT (außer Backup, Wiederherstellung)" status_wait
check "Container-DNS: Status OK, pasta-Container mit nameserver 169.254.1.1" container_dns
check "Status: Schutzfunktionen OK, kein Hinweis Schutz abgeschaltet" vc protection
check "Checkliste: havora rules ack, Punkt rules erledigt, keine Hinweise" vc checklist
check "security.txt von außen auf einer öffentlichen Site (Expires in der Zukunft)" vc security-txt
[ "$failed" -eq 0 ] || dump_diag
check "AD-Nutzer e2e-anna (Domain Admins), e2e-bert" id_e2e users
check "TOTP für e2e-anna (Code per Mail über Stalwart, IMAP)" id_e2e totp
check "Anmeldung mit TOTP über Caddy (extern)" mc e2e extern 192.0.2.8 login
check "Mail: Zustellung anna → bert (587, vom Server) und IMAP" sh -c "ssh $ssh_opts root@$ip 'cd /; MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py submission e2e-anna e2e-bert && MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py imap e2e-bert'"
check "Dateiserver: smbclient, AD-Nutzer" fe prepare
check "Dateiserver: Adresse 10.91.0.182 (LAN, ARP), Beitritt, DNS, winbind" fe join
check "Dateiserver: Freigabe Projekte, Rechte, nur SMB3" fe rights
check "Dateiserver: nur intern, DC unverändert" fe network
check "Dateiserver: Status OK" fe status
check "Anwenden über havora-admin (admin.$domain, e2e-anna mit 2FA)" sut_long "E2E_CONNECT=$ip python3 /root/e2e/volllauf-admin.py"
check "Nach Anwenden: apply -n leer" idempotent
check "Nach Anwenden: alle Container healthy" fc wait-healthy "$(now)" 600
check "Nach Anwenden: identity vollständig aktiv" identity_up
check "Verlauf der Antwortdatei: havora answers set nennt Pfad, alt, neu" vc answers-history
check "Zweites havora apply (Shell) ohne Fehler" apply_full zwei
check "Nach zweitem apply: alle Container healthy, identity aktiv" sh -c "ssh $ssh_opts root@$ip 'bash /root/e2e/full-checks.sh wait-healthy \$(date +%s) 600' && ssh $ssh_opts root@$ip \"systemctl --user -M hv-identity@ is-active havora-identity-samba.service havora-identity-authelia.service\""
check "Nach zweitem apply: apply -n leer" idempotent
check "Status ohne WARN/CRIT vor dem Neustart" status_wait
[ "$failed" -eq 0 ] || dump_diag

echo "== Neustart, Entsperren über Tang"
t0=$(date +%s)
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
check "rpool/hv entsperrt (Tang)" sut "timeout 180 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "Alle Container healthy nach Neustart (≤ 15 min)" reboot_healthy "$t0"
testnetz_neu
sut "havora-chat sync >/dev/null 2>&1"
check "Status nach Neustart ohne WARN/CRIT" status_wait
check "apply -n nach Neustart leer" idempotent
check "Firewall nach Neustart" firewall_ok
check "exposure list --live nach Neustart" ex live
check "Anmeldung mit TOTP über Caddy nach Neustart" mc e2e extern 192.0.2.8 login
check "Mail nach Neustart: Zustellung und IMAP" sh -c "ssh $ssh_opts root@$ip 'cd /; MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py submission e2e-bert e2e-anna && MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py imap e2e-anna'"
[ "$failed" -eq 0 ] || dump_diag
check "Dateiserver nach Neustart: Adresse, Beitritt" fe join
check "Dateiserver nach Neustart: Rechte, Vorgängerversion" fe after-reboot
check "Dateiserver nach Neustart: nur intern" fe network
check "Speicher nach Neustart" fc memory "'nach Neustart'"
check "Container-DNS nach Neustart" container_dns
check "kein Busfehler 'Message recipient disconnected' (Journal ohne systemd-logind, apply, apply-auto)" bus_wobble
sut "free -m | sed -n 2,3p; zfs list -o name,used,avail -d1 rpool; podman images 2>/dev/null | wc -l" | sed 's/^/       Platz: /'

echo "== Messwerte"
sed 's/^/       /' "$out-messung.txt"
if [ "${KEEP:-}" != 1 ]; then cleanup; fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
